"""Render section 12.2 controls through the registered engine and a scored scsynth.

First run test_sliced_link_fixture.py --traces DIR. Pass --traces DIR with the
section's source WAV and a new output directory. The dedicated
loopback server needs JACK, scsynth, sclang and the norns sources (NORNS_DIR).
The native check runner owns the server and its teardown. No device is used.
"""
import argparse
from array import array
import hashlib
import json
import math
import os
from pathlib import Path
import subprocess
import sys
import wave

from rig import new_evidence

HERE = Path(__file__).resolve().parent
SOURCE_SHA = "0f20b83b4f2431fac42893e42ba05b736b07e87e9883201ee99ffe1d6ff3fe4c"
RATE = 48000
BLOCK = 64
BARS = 4
ARMS = (("stretch", 120), ("stretch", 90), ("stretch", 160), ("repitch", 90))
FAULTS = ("missing", "reattack", "wrong-id", "short-tail", "bar-late", "wrong-repitch")
COMMANDS = {"setGrainSource", "setGrainParam", "setMasterDrift", "setReverb", "setVoiceType",
            "setVoiceParam", "setModSource", "setModAmpAmt", "setModFreqAmt", "setModSpeed",
            "setNotePool", "voiceOn", "voiceOff", "retrigger", "noteRegion", "noteExpression", "noteOn", "noteOff", "hit"}
DEFS = ("strataGrainBuf", "strataVoiceMix", "strataFilter", "strataMaster")


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def snapshot_inputs(source, traces, native, expected):
    source_bytes = source.read_bytes()
    if hashlib.sha256(source_bytes).hexdigest() != expected:
        raise ValueError("source digest differs from the section 12.2 fixture")
    stored = new_evidence(native / "source.wav")
    stored.write_bytes(source_bytes)
    snapshots = {}
    for mode, bpm in ARMS:
        name = f"{mode}-{bpm}"
        path = new_evidence(native / (name + ".lua.json"))
        path.write_bytes((traces / (name + ".json")).read_bytes())
        snapshots[name] = path
    return stored, snapshots


def check_dispatches(trace, grid):
    launches = [e for e in trace["events"] if e["command"] in ("voiceOn", "retrigger", "noteOn")]
    if [e["frame"] for e in launches] != grid:
        raise ValueError("real dispatched hit frames differ from the nominal grid")
    start = trace["launch_beat"]
    if not math.isfinite(start) or start % 4 != 0:
        raise ValueError("expected an independently armed Link bar")
    for i, (event, hit) in enumerate(zip(launches, trace["observed"], strict=True)):
        command, args = event["command"], event["args"]
        slot = args[1] + 1 if command == "noteOn" else 1
        number = i % 8 + 1
        if (args[0] != 0 or slot != hit["slot"] or not 1 <= slot <= 8 or hit["voice"] != 1
                or hit["pitch"] != 60 or hit["step"] != number or hit["hit"] != 1
                or hit["region"] != [(number - 1) / 8, .125]
                or not math.isclose(hit["beat"], start + i / 2, rel_tol=0, abs_tol=1e-7)
                or (command == "voiceOn") != (i == 0)):
            raise ValueError(f"real dispatch and sequencer receipt disagree at hit {i + 1}")


def calibration(trace, mode, bpm, fault=None):
    """Use real sequencer dispatches; alter only the named control's region or timing."""
    step = RATE * 30 // bpm
    grid = [index * step for index in range(BARS * 8)]
    observed = trace["observed"]
    if (trace["mode"] != mode or trace["bpm"] != bpm or trace["sample_rate"] != RATE
            or trace["expected_hit_frames"] != grid
            or [hit["slice"] for hit in observed] != list(range(1, 9)) * BARS):
        raise ValueError("trace does not contain four ordered bars in the selected mode")
    check_dispatches(trace, grid)
    settings = trace["settings"]
    if (settings["frames"], settings["slot"], settings["voice"], settings["markers"]) != (
            96000, 8, 1, list(range(0, 96000, 12000))):
        raise ValueError("unexpected fixture buffer, markers or voice")
    if settings["root"] != 60 or settings["pool"] < 4 or settings["controls"]["v1_note_cap"] < 4:
        raise ValueError("unexpected note root, voice cap or pool")
    routes = settings["routes"]
    if len(routes) != 7 or any(len(route) != 7 or any(v is not False for v in route.values()) for route in routes):
        raise ValueError("the seven voices must have their external routes off")
    # Keep the entire prelaunch timeline. The first load uses the checked source
    # on this machine. The live allocator has already read the note pool at init.
    origin = BLOCK * 2 - min(0, min(e["frame"] for e in trace["events"])) + RATE
    groups = {}
    loads = []
    for event in trace["events"]:
        frame, name, args = event["frame"], event["command"], event["args"]
        if name == "loadBuffer":
            loads.append(event)
            continue
        groups.setdefault(frame, []).append((name, *args))
    if len(loads) != 1 or loads[0]["frame"] >= 0 or loads[0]["args"][::2] != [7, 0]:
        raise ValueError("trace needs the prelaunch source load into slot 8")
    launches = dict(zip(grid, observed))
    target = grid[20]  # own note, with just its region and retrigger on this step
    if groups[target] != [("setGrainParam", 0, "regionStart", .5),
                           ("setGrainParam", 0, "regionLength", .125), ("retrigger", 0, .8)]:
        raise ValueError("adverse control target differs from the real dispatch")
    if fault == "missing":
        del groups[target]
        del launches[target]
    elif fault == "reattack":
        groups[target + step // 2] = list(groups[target])
        launches[target + step // 2] = launches[target]
    elif fault == "wrong-id":
        groups[target][0] = ("setGrainParam", 0, "regionStart", .625)
    elif fault == "short-tail":
        groups[target][1] = ("setGrainParam", 0, "regionLength", .0625)
    events, hits = [(BLOCK * 2, "setNotePool", settings["pool"])], []
    for frame in sorted(groups):
        scheduled = origin + frame + (8 * step if fault == "bar-late" and frame >= 0 else 0)
        for command in groups[frame]:
            if fault == "wrong-repitch" and command[:3] == ("setGrainParam", 0, "followRate"):
                command = (*command[:3], 1)
            events.append((scheduled, *command))
        if frame in launches:
            hit = launches[frame]
            region = hit["region"]
            slot = hit["slot"] - 1  # Lua slots are numbered from one
            bad_id = frame == target and fault == "wrong-id"
            cut = frame == target and fault == "short-tail"
            hits.append({"frame": scheduled, "slice": hit["slice"] + int(bad_id), "slot": slot,
                         "start": .625 if bad_id else region[0], "length": .0625 if cut else region[1]})
            events.append((scheduled, "hit", slot))
    return events, hits, origin


def split_witness(source, destination, hits):
    """The third channel stamps the actual block in which the server acted."""
    with wave.open(str(source), "rb") as wav:
        if (wav.getnchannels(), wav.getsampwidth(), wav.getframerate()) != (3, 2, RATE):
            raise ValueError("expected 48 kHz, three-channel, 16-bit witness WAV")
        frames = wav.getnframes()
        data = array("h", wav.readframes(frames))
    if sys.byteorder != "little":
        data.byteswap()
    stamps = [(i, round(v / 256)) for i, v in enumerate(data[2::3]) if v]
    if [label for _, label in stamps] != list(range(1, len(hits) + 1)):
        raise ValueError("missing or duplicate scored hit witness")
    for hit, (actual, _) in zip(hits, stamps):
        if abs(actual - hit["frame"]) >= BLOCK:
            raise ValueError("server block is outside the scored hit")
        hit["server_block_frame"] = actual
    stereo = array("h", [0]) * (2 * frames)
    stereo[::2], stereo[1::2] = data[::3], data[1::3]
    if sys.byteorder != "little":
        stereo.byteswap()
    with wave.open(str(destination), "wb") as wav:
        wav.setparams((2, 2, RATE, frames, "NONE", "not compressed"))
        wav.writeframes(stereo.tobytes())
    return frames


def write_trace(path, events):
    lines = []
    for frame, command, *args in events:
        if command not in COMMANDS or type(frame) is not int or frame < 0:
            raise ValueError("invalid fixture command or frame")
        values = []
        for value in args:
            if isinstance(value, str):
                if not value.isidentifier():
                    raise ValueError("invalid engine control name")
                values.append("@" + value)
            elif isinstance(value, (int, float)) and math.isfinite(value):
                values.append(str(value))
            else:
                raise ValueError("invalid engine argument")
        lines.append("\t".join([str(frame), command, *values]))
    new_evidence(path).write_text("\n".join(lines) + "\n")


def grain_pins(mode, bpm, fault):
    return {"bufFrames": 96000, "bufRateScale": 1, "bufPos": 0, "bufRate": 1, "bufScan": bpm / 120,
            "followRate": bpm / 120 if mode == "repitch" and fault != "wrong-repitch" else 1,
            "pitchShift": 1, "noteBend": 1, "grainSize": .02, "grainDensity": 100, "grainProb": 1,
            "grainMode": 0, "scanMode": 2, "freeze": 0, "slotGain": 1, "scanHold": 0, "scrubRate": 0,
            "loopStart": 0, "loopLength": 1, "scaleNote": 60, "panSpread": 0, "posSpread": 0,
            "reverseProb": 0, "pitchJitter": 0, "panJitter": 0, "sizeJitter": 0, "arpOn": 0,
            "intervalCount": 0, "quantize": 0, "windowShape": .5, "windowSkew": 0,
            "modFreqAmt1": 0, "modFreqAmt2": 0, "modFreqAmt3": 0}


def check_pins(controls, pins):
    for key, expected in pins.items():
        if not math.isclose(controls.get(key, float("nan")), expected, abs_tol=1e-6):
            raise ValueError(f"{key} read back {controls.get(key)}, expected {expected}")


def check_grain(controls, hit, required):
    check_pins(controls, dict(required, regionStart=hit["start"], regionLength=hit["length"]))


def check_routing(graph, grain_outputs):
    if not all(k in graph for k in ("strataVoiceMix", "strataFilter", "strataMaster")):
        raise ValueError("incomplete dry routing readbacks")
    stage, filt, master = (graph[k] for k in ("strataVoiceMix", "strataFilter", "strataMaster"))
    if (not grain_outputs or any(out != stage["otherIn"] for out in grain_outputs)
            or stage["out"] != filt["in"] or filt["out"] != master["in"]
            or min(stage["otherIn"], stage["out"], filt["out"], master["out"]) < 3
            or len({stage["otherIn"], stage["out"], filt["out"], master["out"]}) != 4):
        raise ValueError("dry routing differs from the grain, stage, filter and master path")


def verify_readbacks(path, hits, required, pool):
    readbacks = []
    by_frame = {h["frame"]: h for h in hits}
    measured = []
    states, graph, graph_ids = {}, {}, {}
    grain_outputs = []
    for line in path.read_text().splitlines():
        frame, kind, node, *pairs = line.split("\t")
        controls = {k: float(v) for k, v in zip(pairs[::2], pairs[1::2], strict=True)}
        frame = int(frame)
        if kind in ("strataVoiceMix", "strataFilter", "strataMaster"):
            if frame == 0:
                if kind in graph:
                    raise ValueError("duplicate dry graph readback")
                graph[kind], graph_ids[kind] = controls, int(node)
            elif kind == "strataVoiceMix":
                if graph_ids.get(kind) != int(node):
                    raise ValueError("stage node differs from the original routing")
                check_pins(controls, {k: graph[kind][k] for k in ("out", "otherIn", "synthIn")})
        if kind == "Engine_Strata":
            if frame in states or frame not in by_frame:
                raise ValueError("unexpected engine hit state")
            check_pins(controls, {"slot": by_frame[frame]["slot"]})
            check_pins(controls, {"source": 8, "root": 60, "pool": pool, "bufFrames": 96000, "sourceRate": RATE})
            states[frame] = controls
        elif kind == "strataGrainBuf":
            state = states.get(frame)
            if state is None or int(node) != state["grainNode"]:
                raise ValueError("grain node differs from the engine slot at the hit")
            check_pins(controls, {k: state[k] for k in ("bufnumL", "bufnumR")})
            grain_outputs.append(controls["out"])
            check_grain(controls, by_frame[frame], required)
            by_frame[frame]["node"] = int(node)
            measured.append(frame)
        elif kind == "strataVoiceMix" and frame > 0:
            check_pins(controls, {"dry": 1, "delaySend": 0, "reverbSend": 0, "filterMix": 0,
                                  "seqGate": 0, "voiceMute": 0, "modAmpAmt1": 0, "modAmpAmt2": 0, "modAmpAmt3": 0})
        elif kind == "strataMaster":
            check_pins(controls, {"drift": 0})
        elif kind == "strataFilter":
            check_pins(controls, {"mix": 0})
        readbacks.append({"frame": frame, "synth": kind, "node": int(node), "controls": controls})
    check_routing(graph, grain_outputs)
    if len(set(graph_ids.values())) != 3 or measured != list(by_frame) or not any(r["synth"] == "strataVoiceMix" and r["frame"] > 0 for r in readbacks):
        raise ValueError("incomplete live node readbacks")
    return readbacks


def render(source, folder, mode, bpm, fault, port, trace_path):
    name = f"{mode}-{bpm}" + (f"-{fault}" if fault else "")
    native = folder / "native"

    def path(ext):
        return native / (name + ext)
    trace = json.loads(trace_path.read_text())
    events, hits, downbeat = calibration(trace, mode, bpm, fault)
    write_trace(path(".tsv"), events)
    env = dict(os.environ, STRATA_SC_PORT=str(port), STRATA_ENGINE_CHECK_ONE_SCLANG="1",
               STRATA_SLICE_ARM=name, STRATA_SLICE_DIR=str(native), STRATA_SLICE_SOURCE=str(source),
               STRATA_ENGINE_CHECK_SCRIPT=str(HERE / "sliced_link_render.scd"),
               ENGINE_CHECK_TIMEOUT="90", QT_QPA_PLATFORM="offscreen", QTWEBENGINE_DISABLE_SANDBOX="1")
    with path(".build.log").open("x") as log:
        subprocess.run([HERE.parent / "run_engine_check.sh"], env=env, stdout=log,
                       stderr=subprocess.STDOUT, check=True)
    readbacks = verify_readbacks(path(".readbacks.tsv"), hits, grain_pins(mode, bpm, fault), trace["settings"]["pool"])
    witness = path(".witness.wav")
    with path(".nrt.log").open("x") as log:
        subprocess.run(["scsynth", "-D", "0", "-i", "0", "-o", "3", "-z", str(BLOCK),
                        "-N", path(".osc"), "_", witness, str(RATE), "WAV", "int16"],
                       stdout=log, stderr=subprocess.STDOUT, check=True, timeout=60, cwd=native)
    nrt = path(".nrt.log").read_text()
    if any(error in nrt for error in ("FAILURE", "ERROR", "alloc failed", "Too many grains")):
        raise ValueError(f"scsynth error in {name}.nrt.log")
    audio = new_evidence(folder / (name + ".wav"))
    frames = split_witness(witness, audio, hits)
    return {"mode": mode, "bpm": bpm, "fault": fault, "downbeat_frame": downbeat, "lua_trace_sha256": digest(trace_path), "bars": BARS,
            "sample_rate": RATE, "frames": frames, "events": hits, "readbacks": readbacks,
            "expected_hit_frames": [downbeat + f for f in trace["expected_hit_frames"]],
            "wav_sha256": digest(audio), "score_sha256": digest(path(".osc")),
            "commands_sha256": digest(path(".tsv")), "readbacks_sha256": digest(path(".readbacks.tsv")),
            "witness_sha256": digest(witness)}


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("source", type=Path)
    ap.add_argument("output", type=Path)
    ap.add_argument("--traces", required=True, type=Path, help="four fixture trace JSON files")
    ap.add_argument("--port", type=int, default=58713)
    args = ap.parse_args()
    source, folder = args.source.resolve(), args.output.resolve()
    folder.mkdir(parents=True, exist_ok=True)
    if any(folder.iterdir()):
        ap.error("render output directory must be empty")
    native = folder / "native"
    native.mkdir()
    source, traces = snapshot_inputs(source, args.traces, native, SOURCE_SHA)
    input_hashes = {p: digest(p) for p in (source, *traces.values())}
    report = {"source_sha256": SOURCE_SHA, "arms": {}, "synthdefs": {},
              "server": subprocess.check_output(["scsynth", "-v"], text=True).strip(), "block_size": BLOCK}
    cases = [(mode, bpm, None) for mode, bpm in ARMS]
    cases += [("repitch", 90, f) if f == "wrong-repitch" else ("stretch", 120, f) for f in FAULTS]
    for mode, bpm, fault in cases:
        trace = traces[f"{mode}-{bpm}"]
        arm = render(source, folder, mode, bpm, fault, args.port, trace)
        name = f"{mode}-{bpm}" + (f"-{fault}" if fault else "")
        report["arms"][name] = arm
        if digest(source) != input_hashes[source] or digest(trace) != input_hashes[trace]:
            raise ValueError("private source or trace changed during native scoring")
        defs = {d: digest(native / (name + "-" + d + ".scsyndef")) for d in DEFS}
        if report["synthdefs"] and defs != report["synthdefs"]:
            raise ValueError("deployed SynthDef digest changed between scores")
        report["synthdefs"] = defs
        new_evidence(native / (name + ".json")).write_text(json.dumps(arm, indent=2) + "\n")
        print(name, arm["wav_sha256"], flush=True)
    new_evidence(folder / "render.json").write_text(json.dumps(report, indent=2) + "\n")


if __name__ == "__main__":
    main()
