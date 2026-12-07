"""#6 sections 8.3 and 8.5. Record buffer 8 through the script, then read
its scratch WAV. All timing is in recorded samples or on the device clock."""
import hashlib
import math
import os
import re
import time
import struct
import uuid
from contextlib import ExitStack, contextmanager
from pathlib import Path

import judge
import late
import norns
import section7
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


STAMP_FRAME, STAMP_BIT = round(1.75 * RATE), 8


def drum_signal(capture=None):
    """Four identical attacks at nonperiodic times. The 2 ms leading
    transient is below the -12 dB trigger. The body alone can arm the take."""
    samples = [0.] * (LENGTH * RATE)
    for hit in HITS:
        start = round(hit * RATE)
        for i in range(ATTACK):
            samples[start + i] = 0.06 * math.sin(2 * math.pi * 1000 * i / RATE)
        for i in range(960):
            samples[start + BODY_DELAY + i] = 0.8 * math.exp(-i / 270) * math.cos(2 * math.pi * 260 * i / RATE)
    # A quiet 21 ms bipolar code after the last drum identifies the actual
    # capture even when independently recorded drum waveforms are identical.
    if capture is not None:
        code = int(capture, 16)
        for i in range(128):
            value = .12 if code >> i & 1 else -.12
            start = STAMP_FRAME + i * STAMP_BIT
            samples[start:start + STAMP_BIT] = [value] * STAMP_BIT
    return samples


def stamp_matches(raw, take, first_body):
    # The body aligns this take to the source, independently of its gain.
    start = first_body + STAMP_FRAME - round(HITS[0] * RATE) - BODY_DELAY
    if start < 0 or start + 128 * STAMP_BIT > len(take):
        return False
    for i in range(0, 128 * STAMP_BIT, STAMP_BIT):
        if raw[STAMP_FRAME + i] * sum(take[start+i:start+i+STAMP_BIT]) <= 0:
            return False
    return True


def drum_errors(source, take, rate, gains=None, attacks=None):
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
        if gains is not None:
            gains.append(gain)
        a = expected - BODY_DELAY
        start = actual - BODY_DELAY
        captured = [take[start+k] / gain if start+k >= 0 else 0 for k in range(ATTACK)]
        if attacks is not None:
            attacks.append(captured)
        residual = sum((observed - expected) ** 2 for observed, expected in zip(captured, source[a:a+ATTACK]))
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


def offset_result(offsets, period):
    if abs(offsets["wrong"] - offsets["beat"] - round(DISPLACE * RATE)) > 2 * period:
        return "displaced control unresolved"
    if any(abs(offsets[key]) > period for key in ("beat", "bar")):
        return "outside one block"
    return "aligned"


def measure_clock(data, channels, clock_name):
    offsets = {}
    period = data["block_frames"]
    if type(period) is not int or not 0 < period < RATE * DISPLACE / 2:
        raise ValueError("unread server block size")
    for name, quantum, shift in (("wrong", 1, DISPLACE), ("beat", 1, 0), ("bar", 4, 0)):
        trial = data["trials"][name]
        fields = ("sync", "threshold", "source", "beat_seconds", "arm_beat", "target", "shift",
                  "server_lead", "arm_wall", "target_beat", "target_wall", "target_beat_seconds")
        if any(type(trial[key]) not in (int, float) or not math.isfinite(trial[key]) for key in fields):
            raise ValueError("nonfinite or untyped clock reading for " + name)
        if (trial["clock"] != clock_name or trial["sync"] != (2 if quantum == 1 else 3)
                or not 0 < trial["beat_seconds"] or trial["shift"] != shift
                or not 0.1 < trial["arm_beat"] % 4 < 0.5
                or trial["target"] != (math.floor(trial["arm_beat"] / quantum) + 1) * quantum
                or trial["server_lead"] <= 0 or trial["server_lead"] >= 4
                or any(type(trial[key]) is not int for key in ("source", "threshold", "sync"))
                or trial["source"] != 2 or trial["threshold"] != 1):
            raise ValueError("clock, source or marker schedule unread for " + name)
        if (not 0 <= trial["arm_wall"] < 1000 or not 0 <= trial["target_wall"] < 1000
                or not 0 < trial["target_beat_seconds"] or not 0 < trial["beat_seconds"]):
            raise ValueError("clock readings outside their range")
        elapsed = (trial["target_wall"] - trial["arm_wall"]) % 1000
        predicted = (trial["target"] - trial["arm_beat"]) * trial["beat_seconds"]
        wake_late = (trial["target_beat"] - trial["target"]) * trial["target_beat_seconds"]
        if abs(wake_late) > period / RATE or abs(elapsed - wake_late - predicted) > period / RATE:
            return judge.NOT_YET, "%s phase moved or boundary wake was late: expected %.6f s, observed %.6f s" % (
                name, predicted, elapsed - wake_late)
        values = [marker_offset(c, RATE) for c in channels(name)]
        if None in values or values[0] != values[1]:
            raise ValueError("no unique stereo marker pair in " + name)
        offsets[name] = values[0]
    result = offset_result(offsets, period)
    text = "%s beat %+d, bar %+d frames (marker minus expected), displaced control %+d; server block %d" % (
        clock_name, offsets["beat"], offsets["bar"], offsets["wrong"], period)
    if result == "displaced control unresolved":
        return judge.NOT_YET, "deliberately displaced marker did not measure its displacement: %s" % offsets
    if result == "outside one block":
        return judge.FAILED, text
    return judge.PASSED, text


def assess(rig, data, item):
    """Recompute from the identified run's unmodified WAVs, including its controls."""
    try:
        commit, unit = data["commit"], board(data["model"])
        if not commit or not unit or data["restored"] is not True or data["kind"] != ITEMS[item]:
            return judge.NOT_YET, data.get("error") or "missing device, run or restoration evidence"
        context = run_context(data)
        if not re.fullmatch("[a-f0-9]{32}", data["capture"]) or not re.fullmatch("[a-f0-9]{64}", data["hardware"]):
            raise ValueError("capture or hardware identity unavailable")
        ledger = rig.read_json("runs.json", {})
        if context != ledger.get(manifest(item, unit)):
            return judge.NOT_YET, "manifest and run ledger disagree"

        broken = data["engine_broken"]
        if broken is not None:
            if not isinstance(broken, list) or len(broken) != 2 or not all(isinstance(x,str) and x for x in broken):
                raise ValueError("incomplete engine probe")
            return judge.FAILED, "engine broken during capture: %s (%s)" % tuple(broken)

        def channels(name):
            record = data["files"][name]
            relative = record["path"]
            if relative != "8/timing-%s/%s.wav" % (data["capture"], name) or ledger.get(relative) != context:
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
            verdict, text = measure_clock(data, channels, "internal")
            if verdict == judge.PASSED:
                return judge.NOT_YET, text + "; internal aligned within one scheduling block; Link needs a second peer"
            return verdict, text

        xruns = data["input_xruns"]
        if not isinstance(xruns, dict) or any(type(xruns.get(key)) is not int or xruns[key] != 0
                                              for key in ("free", "threshold", "erased")):
            raise ValueError("JACK input generator xruns during playback: %s" % xruns)
        source, free, triggered, erased, erased_source = [channels(name) for name in
                                                          ("source", "free", "threshold", "erased", "erased-source")]
        if (data["trials"] != {"free": [1, 1, 1], "threshold": [1, 1, 8], "erased": [1, 1, 8]}
                or any(type(x) is not int for values in data["trials"].values() for x in values)):
            raise ValueError("input, sync or -12 dB threshold readback unavailable")
        template = drum_signal(data["capture"])
        all_errors, omissions, mismatches = [], [], []
        for raw, baseline, armed, broken, negative_raw in zip(source, free, triggered, erased, erased_source):
            start = round(HITS[0] * RATE)
            if (negative_raw[:start] != raw[:start] or negative_raw[start+ATTACK:] != raw[start+ATTACK:]
                    or len(negative_raw) != len(raw) or any(negative_raw[start:start+ATTACK])):
                raise ValueError("negative source differs outside the removed attack")
            # The loud body that opens the threshold gate must be within
            # the 10 ms pre-roll plus the 4 ms body delay and a server block.
            block = data["block_frames"]
            if type(block) is not int or not 0 < block <= BODY_DELAY:
                raise ValueError("server block size unread")
            for trial in (baseline, armed, broken):
                first = body_frame(trial)
                if first is None or not stamp_matches(raw, trial, first):
                    raise ValueError("recorded capture ID missing or different")
            for trial in (armed, broken):
                frame = body_frame(trial)
                if frame is None or frame > round(.010 * RATE) + BODY_DELAY + block:
                    raise ValueError("no threshold-triggered start at the first body")
            if max(abs(x - y) for x, y in zip(template, raw)) > 2/32768 or len(raw) != len(template):
                raise ValueError("drum source differs from the proof signal")
            baseline_gains, armed_gains, broken_gains = [], [], []
            free_attacks, armed_attacks = [], []
            reference = drum_errors(raw, baseline, RATE, baseline_gains, free_attacks)
            actual = drum_errors(raw, armed, RATE, armed_gains, armed_attacks)
            negative = drum_errors(raw, broken, RATE, broken_gains)
            if reference is None or actual is None or negative is None:
                raise ValueError("cannot match all four drum bodies")
            # At each hit, quantizing the original and the scaled copy adds
            # at most one PCM16 step each. Scale the bound by the observed
            # body gain and the RMS of that hit's relatively quiet attack.
            floors, negative_floors = [], []
            for i, hit in enumerate(HITS):
                start = round(hit * RATE)
                expected = raw[start:start+ATTACK]
                rms = math.sqrt(sum(v*v for v in expected) / ATTACK)
                scale = 2 / (32768 * rms)
                free_step, armed_step, erased_step = [
                    scale * (1 + 1/gains[i]) for gains in (baseline_gains, armed_gains, broken_gains)]
                if reference[i] > free_step or reference[i] + max(free_step, armed_step, erased_step) >= .5:
                    raise ValueError("hit %d has insufficient fidelity on channel %d" % (i+1, len(all_errors)+1))
                # The RMS can hide a clipped leading interval. Compare each
                # signed sample using the corresponding free-path residual
                # plus this take's quantization error, both in source units.
                free_residual = [abs(v - ref) for v, ref in zip(free_attacks[i], expected)]
                if max(free_residual) > free_step * rms:
                    raise ValueError("free attack has unresolved samples at hit %d on channel %d" %
                                     (i+1, len(all_errors)+1))
                tolerance = armed_step * rms
                if all(abs(v) <= tolerance for v in armed_attacks[i]):
                    omissions.append((len(all_errors)+1, i+1))
                else:
                    for k, (v, ref, residual) in enumerate(zip(armed_attacks[i], expected, free_residual)):
                        if abs(v-ref) > residual + tolerance:
                            mismatches.append((len(all_errors)+1, i+1, k))
                            break
                floors.append(reference[i] + armed_step)
                negative_floors.append(reference[i] + erased_step)
            if (abs(negative[0] - 1) > negative_floors[0]
                    or any(err > limit for err, limit in zip(negative[1:], negative_floors[1:]))):
                raise ValueError("erased control did not isolate the first attack")
            all_errors.append((actual, floors))
        text = "four gain-normalized attack errors (1 for omission), and per-hit free-take bounds: %s" % all_errors
        if omissions:
            return judge.FAILED, text + "; omitted attacks (channel, hit): %s" % omissions
        if mismatches:
            return judge.NOT_YET, text + "; first sample outside the local bound (channel, hit, sample): %s" % mismatches
        if any(error > limit for errors, bounds in all_errors for error, limit in zip(errors, bounds)):
            return judge.NOT_YET, text + "; the difference exceeds the corresponding control"
        return judge.PASSED, text
    except (KeyError, OSError, ValueError, IndexError, TypeError, ArithmeticError, struct.error) as error:
        return judge.NOT_YET, "measurement incomplete: %s" % error


def capture_graph(rig, path, capture, fault, attributed):
    """Keep the first graph fault observed against this capture. Older
    aggregate verdicts did not identify which contributing board was probed."""
    folder = "8/timing-" + capture
    probe = folder + "/engine-probe.json"
    ledger = rig.read_json("runs.json", {})
    context = ledger.get(path)
    if fault and probe not in ledger and context and context.get("capture") == capture:
        record = dict(capture=capture, broken=list(fault), attributed=attributed)
        rig.save_json(folder, "engine-probe", record, run=context)
        ledger[probe] = context
    if probe not in ledger and not os.path.isfile(os.path.join(rig.out, probe)):
        return None
    record = rig.read_json(probe, {})
    broken = record.get("broken") if isinstance(record, dict) else None
    if (not context or context != ledger.get(probe) or context.get("capture") != capture
            or not isinstance(broken, list) or len(broken) != 2 or not all(isinstance(v, str) and v for v in broken)
            or record.get("capture") != capture or type(record.get("attributed")) is not bool):
        return judge.NOT_YET, "incomplete graph probe for " + capture, probe
    label = ("engine broken during capture" if record["attributed"]
             else "retained aggregate graph fault (affected capture unrecorded)")
    return judge.FAILED, label + ": %s (%s)" % tuple(broken), probe


def judgments(rig, item, probe_capture=None):
    previous = rig.read_json("verdicts.json", {}).get(item, {})
    prior_captures = set(re.findall(r"8/timing-([a-f0-9]{32})/", previous.get("evidence", "")))
    parts, files, commits = [], [], set()
    measured = []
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
        if isinstance(data, dict) and isinstance(data.get("files"), dict):
            for record in data["files"].values():
                relative = record.get("path") if isinstance(record, dict) else None
                if isinstance(relative, str) and re.fullmatch(r"8/timing-[a-f0-9]{32}/[a-z-]+\.wav", relative):
                    files.append(relative)
        capture = data.get("capture") if isinstance(data, dict) else None
        if isinstance(capture, str) and re.fullmatch("[a-f0-9]{32}", capture):
            fault, attributed = None, False
            if rig.engine_broken and probe_capture in (None, capture):
                fault, attributed = rig.engine_broken, probe_capture == capture
            elif capture in prior_captures and previous.get("engine_broken"):
                fault, attributed = previous["engine_broken"], len(prior_captures) == 1
            graph = capture_graph(rig, path, capture, fault, attributed)
            if graph:
                graph_verdict, graph_text, probe = graph
                files.append(probe)
                if graph_verdict == judge.FAILED or verdict != judge.FAILED:
                    verdict, text = graph_verdict, graph_text
        if verdict == judge.PASSED:
            measured.append(data)
        parts.append((verdict, unit + " " + text))
    verdicts = [verdict for verdict, _ in parts]
    verdict = (judge.FAILED if judge.FAILED in verdicts else
               judge.PASSED if verdicts == [judge.PASSED] * 2 and len(commits) == 1 else judge.NOT_YET)
    text = "; ".join(text for _, text in parts)
    if len(measured) == 2:
        a, b = measured
        if a["capture"] == b["capture"] or a["hardware"] == b["hardware"]:
            verdict = judge.NOT_YET
            text += "; board measurements share a capture or hardware identity"
    if len(commits) > 1:
        text += "; board readings come from different builds"
    evidence = ", ".join(sorted(files))
    # Each board already attributed its own probe above.
    rig.verdict(item, verdict, text, evidence=evidence, judged_from=files, kept={"engine_broken": None})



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


def run_context(data):
    return {key: data[key] for key in ("commit", "date", "capture", "model", "hardware", "engine_broken")}


def fetch_take(rig, out, folder, name):
    # The replace take writes its scratch WAV atomically. The old path was
    # removed before arming, so a timeout can never fetch the preceding take.
    for _ in range(60):
        if (rig.device.ssh("test -s " + SCRATCH_WAV, check=False)[0] == 0 and
                rig.device.lua_value(late.STATE).startswith("false loaded ")):
            dest = rig.evidence_path(folder, name + ".wav", run=run_context(out))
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
    stack.callback(norns.sc_confirmed, rig.device, MARK_OFF, "rig-marker-off",
                   "the marker's removal (section8_timing.MARK_OFF)", wait=3)
    if "rig-marker-ready" not in rig.device.sc(MARK_ON, wait=5, until="rig-marker-ready"):
        raise norns.RigError("marker setup unread")
    stack.callback(run_lua, rig, CANCEL_CLOCK, "rig-sync-canceled")
    run_lua(rig, CANCEL_CLOCK, "rig-sync-canceled")
    for name, quantum, shift in (("wrong", 1, DISPLACE), ("beat", 1, 0), ("bar", 4, 0)):
        clear_slot(rig)
        rig.device.sc('~rig8lead=nil; "rig-lead-clear".postln', wait=3, until="rig-lead-clear")
        fields = run_lua(rig, SYNC_ARM % (2 if quantum == 1 else 3, quantum, MARKERS[0], shift), "rig-sync8").split()
        out["files"][name] = fetch_take(rig, out, folder, name)
        out["trials"][name] = dict(clock=fields[0], sync=int(fields[1]), arm_beat=float(fields[2]),
                                   beat_seconds=float(fields[3]), target=float(fields[4]), source=int(fields[5]),
                                   threshold=int(fields[6]), arm_wall=float(fields[7]), target_beat=float(fields[8]),
                                   target_wall=float(fields[9]), target_beat_seconds=float(fields[10]),
                                   shift=shift, server_lead=float(rig.device.sc_value("~rig8lead")))


CANCEL_CLOCK = ('do local t=rig8_clock; rig8_clock=nil; if t and t.id then clock.cancel(t.id) end; '
                'print("rig-sync-canceled") end')
SYNC_ARM = '''params:set("record_source",2); params:set("record_beats",2); params:set("record_sync",%d);
params:set("record_threshold",1); local t={}; rig8_clock=t; t.id=clock.run(function()
  clock.sync(4,0.25); if rig8_clock~=t then return end
  local b=clock.get_beats(); local w=util.time() %% 1000; local s=clock.get_beat_sec(); local q=%d;
  local target=(math.floor(b/q)+1)*q; record_buffer(8)
  clock.sync(q); if rig8_clock~=t then return end
  local now=clock.get_beats(); local wall=util.time() %% 1000; local sec=clock.get_beat_sec()
  osc.send({"127.0.0.1",57120},"/rig/8/marker",{(wall+(target-now)*sec+%f+%f) %% 1000});
  rig8_clock=nil; print("rig-sync8 "..table.concat({params:string("clock_source"):lower(),
  params:get("record_sync"),b,s,target,params:get("record_source"),params:get("record_threshold"),
  w,now,wall,sec}," ")) end)'''


@contextmanager
def start_input(rig, source):
    """A finite JACK client owns its input ports and samples. Cancellation
    closes its ports even if the host disappears. No shared buffer is used."""
    name = "strata8-" + uuid.uuid4().hex[:16]
    remote = norns.RIG_AUDIO + "/" + name
    rig.device.ssh("mkdir " + remote)
    try:
        rig.device.send(str(Path(__file__).with_name("record_timing_input.py")), remote + "/play.py")
        rig.device.send(source, remote + "/source.wav")
        rig.device.ssh("(cd %s && timeout 16 python3 -u play.py source.wav %s . >port 2>log; echo $? >done) "
                       "</dev/null >/dev/null 2>&1 &" % (remote, name))
        result = rig.device.ssh("cd %s && for i in $(seq 1 60); do test -s port && break; "
                                "test -f done && break; sleep .1; done; test ! -s port || cat port" % remote)
        if not re.fullmatch(r"[0-9]{1,5}", result.strip()) or not 0 < int(result) < 65536:
            diagnostic = rig.device.ssh("cat " + remote + "/log")
            raise norns.RigError("JACK input did not start: " + (diagnostic.strip() or "no valid port published"))
        playback = {"port": int(result)}
        yield playback
        result = rig.device.ssh("cd %s && for i in $(seq 1 40); do test -s done && break; sleep .1; done; "
                                "cat done; cat log" % remote)
        if result.splitlines()[:1] != ["0"]:
            raise norns.RigError("JACK input playback incomplete: " + result)
        counts = re.findall(r"^rig-input-xruns (\d+)$", result, re.M)
        if len(counts) != 1:
            raise norns.RigError("JACK playback xrun count missing")
        playback["xruns"] = int(counts[0])
    finally:
        # A canceled or expired process cannot modify a shared buffer. Keep
        # its cancellation file until its bounded process has closed its ports.
        rig.device.ssh("cd %s || exit 1; touch cancel && for i in $(seq 1 170); do test -s done && break; sleep .1; done; "
                       "rm -f -- source.wav play.py port log done cancel; cd .. && rmdir %s" % (remote, name))


def drums_capture(rig, out, folder, stack):
    samples = drum_signal(out["capture"])
    path = rig.evidence_path(folder, "source.wav", run=run_context(out))
    wavmeasure.write_wav(path, RATE, [samples, samples])
    out["files"]["source"] = {"path": os.path.relpath(path, rig.out), "sha256": digest(path)}
    out["block_frames"] = int(rig.device.sc_value("Crone.server.options.blockSize"))
    out["input_xruns"] = {}
    for name, threshold in (("free", 1), ("threshold", 8), ("erased", 8)):
        clear_slot(rig)
        if name == "erased":
            start = round(HITS[0] * RATE)
            samples[start:start + ATTACK] = [0.] * ATTACK
            path = rig.evidence_path(folder, "erased-source.wav", run=run_context(out))
            wavmeasure.write_wav(path, RATE, [samples, samples])
            out["files"]["erased-source"] = {"path": os.path.relpath(path, rig.out), "sha256": digest(path)}
        with start_input(rig, path) as playback:
            fields = run_lua(rig, '''params:set("record_duration",2); params:set("record_source",1);
              params:set("record_threshold",%d); params:set("record_sync",1); record_buffer(8);
              osc.send({"127.0.0.1",%d},"/rig/8/play",{}); print("rig-drum-take "..table.concat({
              params:get("record_source"),params:get("record_sync"),params:get("record_threshold")}," "))'''
                             % (threshold, playback["port"]), "rig-drum-take")
            out["trials"][name] = list(map(int, fields.split()))
            out["files"][name] = fetch_take(rig, out, folder, name)
        out["input_xruns"][name] = playback["xruns"]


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
        run = rig.this_run()
        serial = rig.device.ssh("tr -d '\\0' </proc/device-tree/serial-number").strip()
        if not re.fullmatch(r"[0-9a-fA-F]{8,32}", serial) or not int(serial, 16):
            raise norns.RigError("hardware serial unavailable")
        out = dict(run, model=model, kind=kind, files={}, trials={}, restored=False, capture=uuid.uuid4().hex,
                   hardware=hashlib.sha256(serial.lower().encode()).hexdigest(),
                   engine_broken=list(rig.engine_broken) if rig.engine_broken else None)
        folder = "8/timing-" + out["capture"]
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
            rig.save_json("8", Path(manifest(item, unit)).stem, out, run=run_context(out))
            judgments(rig, item, probe_capture=out["capture"])
    if incomplete:
        raise norns.RigError("; ".join(incomplete))
    return 0
