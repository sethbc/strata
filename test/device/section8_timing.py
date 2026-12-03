"""#6 sections 8.3 and 8.5. Record buffer 8 through the script, then read
its scratch WAV. All timing is in recorded samples or on the device clock."""
import hashlib
import math
import os
import re
import time
import struct
import uuid
from contextlib import ExitStack
from pathlib import Path

import judge
import late
import norns
import section7
import startup
import technique3
import wavmeasure

RATE = 48000
MARKERS = (0.125, 0.3125)  # two clicks after the boundary, clear of the recorder's 5 ms fade
DISPLACE = 0.0625          # a deliberate 3000-frame timing fault
HITS = (0.65, 0.92, 1.31, 1.64)
ATTACK, BODY_DELAY = 96, 192  # 2 ms quiet attack, louder body 4 ms after onset
LENGTH = 2
SCRATCH_WAV = "dust/audio/strata/scratch/buf8.wav"
PARAMS = ("record_sync", "record_source", "record_threshold", "record_level", "record_loop",
          "record_feedback", "record_beats", "record_duration")
ITEMS = {"8.3": "sync", "8.5": "drums"}
BOARDS = ("pi4", "cm3")


def marker_offset(samples, rate):
    """Both isolated clicks must agree on the sample where the take began."""
    peak = max(map(abs, samples), default=0)
    if peak <= 0:
        return None
    found = [i for i, x in enumerate(samples) if abs(x) >= peak / 2]
    if len(found) != 2:
        return None
    offsets = [i - round(mark * rate) for i, mark in zip(found, MARKERS)]
    return offsets[0] if offsets[0] == offsets[1] else None


def drum_signal():
    """Four identical attacks at nonperiodic times. The 2 ms leading
    transient is below the -12 dB trigger. The body alone can arm the take."""
    samples = [0.] * (LENGTH * RATE)
    for hit in HITS:
        start = round(hit * RATE)
        for i in range(ATTACK):
            samples[start + i] = 0.06 * math.sin(2 * math.pi * 1000 * i / RATE)
        for i in range(960):
            samples[start + BODY_DELAY + i] = 0.8 * math.exp(-i / 270) * math.cos(2 * math.pi * 260 * i / RATE)
    return samples


def drum_errors(source, take, rate):
    """Align each loud body, normalize its gain and compare the quiet attack
    sample for sample. 0 is an exact match, 1 a completely missing attack."""
    if rate != RATE or len(source) != LENGTH * rate or not take:
        return None
    peak = max(map(abs, take))
    if not peak:
        return None
    bodies = []
    last = -rate
    for i, x in enumerate(take):
        if abs(x) >= peak / 2:
            if i - last > rate // 10:
                bodies.append(i)
            last = i
    if len(bodies) != len(HITS):
        return None
    errors = []
    for hit, actual in zip(HITS, bodies):
        expected = round(hit * rate) + BODY_DELAY
        if abs((actual - bodies[0]) - round((hit - HITS[0]) * rate)) > 2:
            return None
        # A take that begins at the loud body is missing the earlier samples.
        gain = take[actual] / source[expected]
        if gain <= 0:
            return None
        a = expected - BODY_DELAY
        start = actual - BODY_DELAY
        residual = sum(((take[start + k] / gain if start + k >= 0 else 0) - source[a + k]) ** 2
                       for k in range(ATTACK))
        errors.append(math.sqrt(residual / sum(x*x for x in source[a:a + ATTACK])))
    return errors


def body_frame(samples):
    peak = max(map(abs, samples), default=0)
    return next((i for i, x in enumerate(samples) if peak and abs(x) >= peak / 2), None)


def board(model):
    if not isinstance(model, str):
        return None
    if section7.is_cm3(model):
        return "cm3"
    if "Raspberry Pi 4 Model" in model:
        return "pi4"
    return None


def manifest(item, unit):
    return "8/record-%s-%s.json" % (ITEMS[item], unit)


def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def assess(rig, data, item):
    """Recompute from the identified run's unmodified WAVs, including its controls."""
    try:
        commit, unit = data["commit"], board(data["model"])
        if not commit or not unit or data["restored"] is not True or data["kind"] != ITEMS[item]:
            return judge.NOT_YET, data.get("error") or "missing device, run or restoration evidence"
        if rig.run_of(manifest(item, unit))["commit"] != commit:
            return judge.NOT_YET, "manifest and run ledger disagree"

        folders = set()

        def channels(name):
            record = data["files"][name]
            relative = record["path"]
            folders.add(os.path.dirname(relative))
            if (len(folders) != 1 or os.path.basename(relative) != name + ".wav"
                    or not re.fullmatch(r"8/timing-[a-f0-9]{32}/[a-z-]+\.wav", relative)
                    or rig.run_of(relative)["commit"] != commit):
                raise ValueError("WAV provenance missing")
            path = os.path.join(rig.out, relative)
            if digest(path) != record["sha256"]:
                raise ValueError("changed WAV " + name)
            rate, audio = wavmeasure.read_wav(path)
            if (rate != RATE or len(audio) != 2 or not all(audio)
                    or not all(math.isfinite(x) for channel in audio for x in channel)):
                raise ValueError("expected stereo 48 kHz " + name)
            return audio

        if item == "8.3":
            offsets = {}
            period = data["block_frames"]
            if type(period) is not int or not 0 < period < RATE * DISPLACE / 2:
                raise ValueError("unread server block size")
            for name, quantum, shift in (("wrong", 1, DISPLACE), ("beat", 1, 0), ("bar", 4, 0)):
                trial = data["trials"][name]
                if (trial["clock"] != "internal" or trial["sync"] != (2 if quantum == 1 else 3)
                        or not 0 < trial["beat_seconds"] or trial["shift"] != shift
                        or not 0.1 < trial["arm_beat"] % 4 < 0.5
                        or trial["target"] != (math.floor(trial["arm_beat"] / quantum) + 1) * quantum
                        or trial["server_lead"] <= 0 or trial["server_lead"] >= 4
                        or trial["source"] != 2 or trial["threshold"] != 1):
                    raise ValueError("clock, source or marker schedule unread for " + name)
                values = [marker_offset(c, RATE) for c in channels(name)]
                if None in values or values[0] != values[1]:
                    raise ValueError("no unique stereo marker pair in " + name)
                offsets[name] = values[0]
            if abs(offsets["wrong"] - offsets["beat"] - round(DISPLACE * RATE)) > 2 * period:
                return judge.NOT_YET, "deliberately displaced marker did not measure its displacement: %s" % offsets
            text = "internal beat %+d, bar %+d frames (marker minus expected), displaced control %+d; server block %d" % (
                offsets["beat"], offsets["bar"], offsets["wrong"], period)
            if any(abs(offsets[key]) > period for key in ("beat", "bar")):
                return judge.FAILED, text
            return judge.NOT_YET, text + "; internal aligned within one scheduling block; Link needs a second peer"

        source, free, triggered, erased = [channels(name) for name in ("source", "free", "threshold", "erased")]
        if data["trials"] != {"free": [1, 1, 1], "threshold": [1, 1, 8], "erased": [1, 1, 8]}:
            raise ValueError("input, sync or -12 dB threshold readback unavailable")
        template = drum_signal()
        all_errors = []
        for raw, baseline, armed, broken in zip(source, free, triggered, erased):
            # The loud body that opens the threshold gate must be within
            # the 10 ms pre-roll plus the 4 ms body delay and a server block.
            block = data["block_frames"]
            if type(block) is not int or not 0 < block <= BODY_DELAY:
                raise ValueError("server block size unread")
            for trial in (armed, broken):
                frame = body_frame(trial)
                if frame is None or frame > round(.010 * RATE) + BODY_DELAY + block:
                    raise ValueError("no threshold-triggered start at the first body")
            if max(abs(x - y) for x, y in zip(template, raw)) > 2/32768 or len(raw) != len(template):
                raise ValueError("drum source differs from the proof signal")
            reference = drum_errors(raw, baseline, RATE)
            actual = drum_errors(raw, armed, RATE)
            negative = drum_errors(raw, broken, RATE)
            if reference is None or actual is None or negative is None:
                raise ValueError("cannot match all four drum bodies")
            # The rig's free take sets the error floor for this path. A full
            # erasure has unit error. Refuse a reference unable to distinguish it.
            floor = max(reference) + 2 / (32768 * max(raw[:round(HITS[0] * RATE) + ATTACK]))
            if floor >= .5:
                raise ValueError("free take cannot distinguish an intact attack from an erased one")
            if abs(negative[0] - 1) > floor or any(error > floor for error in negative[1:]):
                raise ValueError("erased control did not isolate the first attack")
            all_errors.append((actual, floor))
        text = "four gain-normalized attack errors (1 = omitted), and free-take bounds: %s" % all_errors
        if any(abs(error - 1) <= floor for errors, floor in all_errors for error in errors):
            return judge.FAILED, text
        if any(error > floor for errors, floor in all_errors for error in errors):
            return judge.NOT_YET, text + "; the difference exceeds the measured path error"
        return judge.PASSED, text
    except (KeyError, OSError, ValueError, IndexError, TypeError, ZeroDivisionError, struct.error) as error:
        return judge.NOT_YET, "measurement incomplete: %s" % error


def judgments(rig, item):
    parts, files, commits = [], [], set()
    for unit in BOARDS:
        path = manifest(item, unit)
        data = rig.read_json(path, None)
        if data is None:
            parts.append((judge.NOT_YET, unit + " unmeasured"))
            continue
        files.append(path)
        commits.add(rig.run_of(path)["commit"])
        verdict, text = assess(rig, data, item) if isinstance(data, dict) and board(data.get("model")) == unit else (
            judge.NOT_YET, "model does not match the board")
        parts.append((verdict, unit + " " + text))
    verdicts = [verdict for verdict, _ in parts]
    verdict = (judge.FAILED if judge.FAILED in verdicts else
               judge.PASSED if verdicts == [judge.PASSED] * 2 and len(commits) == 1 else judge.NOT_YET)
    text = "; ".join(text for _, text in parts)
    if len(commits) > 1:
        text += "; board readings come from different builds"
    rig.verdict(item, verdict, text, evidence=", ".join(files), judged_from=files)


# The marker is an independent, timestamped synth, placed just after the
# pre-master tap and before the recorder. OffsetOut retains the sub-block
# offset. No code reads the recorder's target time or its synth's start reply.
MARK_ON = r'''(
SynthDef(\rig8mark, { |out| var k = Impulse.ar(0);
    OffsetOut.ar(out, ((k + DelayN.ar(k, 0.1875, 0.1875)) * 0.5)!2);
    Line.kr(0, 1, 0.25, doneAction: 2) }).send(Crone.server);
OSCdef(\rig8mark, { |m| var e = Crone.engine, wall = Date.getDate.rawSeconds % 1000;
    var ahead = (m[1] - wall + 500) % 1000 - 500;
    ~rig8lead = ahead;
    if(ahead > 0) { Crone.server.sendBundle(ahead, ["/s_new", "rig8mark", -1, 3,
        e.synths[\tapPreMaster].nodeID, "out", e.recordSourceBus(1).index]) }
}, '/rig/8/marker'); "rig-marker-ready".postln)'''
MARK_OFF = r'''OSCdef(\rig8mark).free; Crone.server.sendMsg("/d_free", "rig8mark"); ~rig8lead=nil; "rig-marker-off".postln'''


def run_lua(rig, text, marker):
    reply = rig.device.lua(text, wait=10, until=marker)
    lines = [line for line in reply.splitlines() if line.startswith(marker)]
    if not lines:
        raise norns.RigError("no " + marker)
    return lines[-1][len(marker):].strip()


def fetch_take(rig, folder, name):
    # The replace take writes its scratch WAV atomically. The old path was
    # removed before arming, so a timeout can never fetch the preceding take.
    for _ in range(60):
        if (rig.device.ssh("test -s " + SCRATCH_WAV, check=False)[0] == 0 and
                rig.device.lua_value(late.STATE).startswith("false loaded ")):
            dest = rig.evidence_path(folder, name + ".wav")
            rig.device.fetch(SCRATCH_WAV, dest)
            return {"path": os.path.relpath(dest, rig.out), "sha256": digest(dest)}
        time.sleep(.25)
    raise norns.RigError("no completed scratch recording for " + name)


def clear_slot(rig):
    rig.report("clear_buffer(8); rig.status()", "status")
    if late.wait_status(rig, ("empty",), 15) is None:
        raise norns.RigError("slot 8 did not clear")
    rig.device.ssh("rm -f -- " + SCRATCH_WAV)


def sync_capture(rig, out, folder, stack):
    out["block_frames"] = int(rig.device.sc_value("Crone.server.options.blockSize"))
    stack.callback(rig.device.sc, MARK_OFF, wait=3, until="rig-marker-off")
    if "rig-marker-ready" not in rig.device.sc(MARK_ON, wait=5, until="rig-marker-ready"):
        raise norns.RigError("marker setup unread")
    if rig.device.lua_value('params:string("clock_source"):lower()') != "internal":
        raise norns.RigError("internal clock required")
    for name, quantum, shift in (("wrong", 1, DISPLACE), ("beat", 1, 0), ("bar", 4, 0)):
        clear_slot(rig)
        rig.device.sc('~rig8lead=nil; "rig-lead-clear".postln', wait=3, until="rig-lead-clear")
        # At beat .25 of the bar, next beat and next bar are distinct.
        # The physical clock observation and marker precede record_buffer.
        chunk = '''params:set("record_source",2); params:set("record_beats",2); params:set("record_sync",%d);
          params:set("record_threshold",1); clock.run(function() clock.sync(4,0.25);
          local b=clock.get_beats(); local w=util.time() %% 1000; local s=clock.get_beat_sec();
          local q=%d; local target=(math.floor(b/q)+1)*q;
          osc.send({"127.0.0.1",57120},"/rig/8/marker",{(w+(target-b)*s+%f+%f) %% 1000});
          record_buffer(8); print("rig-sync8 "..table.concat({params:string("clock_source"):lower(),
          params:get("record_sync"),b,s,target,params:get("record_source"),params:get("record_threshold")}," ")) end)'''
        fields = run_lua(rig, chunk % (2 if quantum == 1 else 3, quantum, MARKERS[0], shift), "rig-sync8").split()
        out["files"][name] = fetch_take(rig, folder, name)
        out["trials"][name] = dict(clock=fields[0], sync=int(fields[1]), arm_beat=float(fields[2]),
                                   beat_seconds=float(fields[3]), target=float(fields[4]), source=int(fields[5]),
                                   threshold=int(fields[6]), shift=shift, server_lead=float(rig.device.sc_value("~rig8lead")))


def softcut_snapshot(rig, remote):
    """Wait until softcut's asynchronous writer closes this two-second WAV."""
    run_lua(rig, 'softcut.buffer_write_stereo("%s/%s",90,2); print("rig-softcut-snapshot")'
            % (norns.home(), remote), "rig-softcut-snapshot")
    for _ in range(40):
        status, frames = rig.device.ssh("soxi -s " + remote, check=False)
        if status == 0 and frames.strip() == str(RATE * LENGTH):
            # A lossless sample hash: the WAV header may carry different dates.
            return rig.device.ssh("sox -D %s -t raw -e signed-integer -b 24 - | sha256sum" % remote).split()[0]
        time.sleep(.25)
    raise norns.RigError("softcut region backup incomplete: " + remote)


def restore_softcut(rig, backup, expected, level):
    stopped = ("softcut.play(5,0); softcut.play(6,0); softcut.enable(5,0); softcut.enable(6,0); "
               "params:set(\"softcut_level\",%s); " % level)
    run_lua(rig, stopped + 'softcut.buffer_read_stereo("%s/%s",0,90,2); print("rig-drum-off")'
            % (norns.home(), backup), "rig-drum-off")
    check = backup.replace(".wav", "-check.wav")
    try:
        if softcut_snapshot(rig, check) != expected:
            raise norns.RigError("softcut region did not restore; original kept at " + backup)
    finally:
        rig.device.ssh("rm -f -- " + check)
    rig.device.ssh("rm -f -- " + backup)


def drums_capture(rig, out, folder, stack):
    # Use seconds 90-92 of each softcut buffer. Strata's tape owns at most
    # the first 60 seconds. Avoid technique3.play/stop's whole-buffer clear.
    path = rig.evidence_path(folder, "source.wav")
    samples = drum_signal()
    wavmeasure.write_wav(path, RATE, [samples, samples])
    out["files"]["source"] = {"path": os.path.relpath(path, rig.out), "sha256": digest(path)}
    remote = norns.RIG_AUDIO + "/record-timing-drums.wav"
    rig.device.send(path, remote)
    stack.callback(rig.device.ssh, "rm -f -- " + remote)
    level = rig.device.lua_value('params:get("softcut_level")')
    if level == "-inf":
        level = "-math.huge"
    stop = "softcut.play(5,0); softcut.play(6,0);"
    backup = "%s/%s-softcut.wav" % (norns.RIG_AUDIO, os.path.basename(folder))
    previous = softcut_snapshot(rig, backup)
    stack.callback(restore_softcut, rig, backup, previous, level)
    connections = startup.jack_connections(rig.device.ssh("jack_lsp -c"))
    for a, b in technique3.PORTS:
        if (a, b) not in connections and (b, a) not in connections:
            rig.device.ssh("jack_connect %s %s" % (a, b))
            stack.callback(rig.device.ssh, "jack_disconnect %s %s" % (a, b))
    setup = ['params:set("softcut_level",-math.huge);']
    for ch, voice in enumerate(technique3.VOICES, 1):
        for op, value in (("enable", 1), ("play", 0), ("rec", 0), ("buffer", ch), ("pan", -1 if ch == 1 else 1),
                          ("level", 1), ("rate", 1), ("fade_time", .005), ("loop", 0), ("loop_start", 90),
                          ("loop_end", 92), ("position", 90)):
            setup.append("softcut.%s(%d,%s);" % (op, voice, value))
    run_lua(rig, "".join(setup) + 'print("rig-drum-ready")', "rig-drum-ready")
    out["block_frames"] = int(rig.device.sc_value("Crone.server.options.blockSize"))
    for name, threshold in (("free", 1), ("threshold", 8), ("erased", 8)):
        clear_slot(rig)
        if name == "erased":
            start = round(HITS[0] * RATE)
            samples[start:start + ATTACK] = [0.] * ATTACK
            negative = rig.evidence_path(folder, "erased-source.wav")
            wavmeasure.write_wav(negative, RATE, [samples, samples])
            rig.device.send(negative, remote)
        run_lua(rig, stop + 'softcut.buffer_read_stereo("%s/%s",0,90,2); print("rig-drum-load")'
                % (norns.home(), remote), "rig-drum-load")
        time.sleep(1)
        # Start playback and arm together; the file has 650 ms of silence.
        fields = run_lua(rig, stop + '''params:set("record_duration",2); params:set("record_source",1);
          params:set("record_threshold",%d); params:set("record_sync",1);
          softcut.position(5,90); softcut.position(6,90); record_buffer(8);
          softcut.play(5,1); softcut.play(6,1); clock.run(function() clock.sleep(2);
          softcut.play(5,0); softcut.play(6,0) end); print("rig-drum-take "..table.concat({
          params:get("record_source"), params:get("record_sync"), params:get("record_threshold")}," "))''' % threshold,
                         "rig-drum-take")
        out["trials"][name] = list(map(int, fields.split()))
        out["files"][name] = fetch_take(rig, folder, name)


def record_timing(rig, which="all"):
    if which not in ("all", "sync", "drums"):
        raise norns.RigError("record_timing takes sync, drums or all")
    model = section7.board_model(rig)
    unit = board(model)
    if unit is None:
        raise norns.RigError("unrecognized section 8 board: " + model)
    incomplete = []
    for item, kind in ITEMS.items():
        if which not in ("all", kind):
            continue
        out = {"model": model, "kind": kind, "commit": rig.this_run()["commit"], "files": {}, "trials": {},
               "restored": False}
        folder = "8/timing-" + uuid.uuid4().hex
        try:
            if kind == "sync" and rig.device.lua_value('params:string("clock_source"):lower()') != "internal":
                raise norns.RigError("8.3 needs the internal clock; Link has no measured second peer")
            if not re.fullmatch(r"false empty 0(?:\.0+)?", rig.device.lua_value(late.STATE)):
                raise norns.RigError("slot 8 must be empty before this measurement")
            with ExitStack() as cleanup:
                kept = norns.keep_files(rig, late.KEPT)
                cleanup.callback(norns.put_back_files, rig, kept)
                values = late.saved_params(rig, PARAMS + (("clock_tempo",) if kind == "sync" else ()))
                cleanup.callback(late.restore_params, rig, values)
                cleanup.callback(clear_slot, rig)
                rig.report('params:set("record_feedback",0); params:set("record_loop",1); params:set("record_level",1); '
                           + ('params:set("clock_tempo",120); ' if kind == "sync" else "") + 'rig.status()', "status")
                (sync_capture if kind == "sync" else drums_capture)(rig, out, folder, cleanup)
            out["restored"] = late.saved_params(rig, values) == values and bool(
                re.fullmatch(r"false empty 0(?:\.0+)?", rig.device.lua_value(late.STATE)))
        except (norns.RigError, OSError, ValueError) as error:
            out["error"] = str(error)
            incomplete.append("%s %s" % (item, error))
        finally:
            rig.save_json("8", Path(manifest(item, unit)).stem, out)
            judgments(rig, item)
    if incomplete:
        raise norns.RigError("; ".join(incomplete))
    return 0
