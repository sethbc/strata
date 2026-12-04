"""Section 16.2's ordinary size-0.8 capture and public archive replay."""
import hashlib
import json
from pathlib import Path
import re
import struct
import uuid

import judge
import toggle_frames
import wavmeasure


def collect(rig, out):
    import section16
    session = out["fdn_capture"]
    take = {"id": uuid.uuid4().hex, "case": session["capture"], "unit": session["unit"],
            "commit": session["commit"], "wav": "rm-tail.wav"}
    out["large_reference"] = take
    measured = {}
    section16.toggle_tail_take(rig, measured, take, "reference", "rm-tail", 10)
    for side, row in enumerate((out, out["right_channel"])):
        reading = section16.returned(measured.get("reference_channels", []), side)
        row.setdefault("size", {}).update({"tail_at_size_s": reading.get("tail_s"), "reference_cut": reading.get("cut"),
                       "large_after": reading.get("after"), "large_fall_s": reading.get("fall_s"),
                       "large_capture": reading.get("capture"), "large_channel": reading.get("channel")})


def verified_recording(folder, take):
    """Use the acquisition's independently closed bytes, not a newer rm-tail file."""
    from rig import ENGINE_OUT
    ident = take.get("id")
    if not isinstance(ident, str) or not re.fullmatch("[0-9a-f]{32}", ident):
        return None
    stem = "rm-tail-" + ident
    source = take["raw"]
    ports = [*ENGINE_OUT, "strata16-" + ident[:16] + ":frames"]
    if (source.get("name") != "rm-tail" or source.get("id") != ident or source.get("case") != take.get("case")
            or source.get("unit") != take.get("unit") or source.get("commit") != take.get("commit")
            or not isinstance(source.get("target"), str) or source["target"].rpartition("@")[2] != take["unit"]
            or source.get("seconds") != 10 or source.get("local") != stem + ".wav"
            or source.get("transferred") is not True or take.get("ports") != ports or source.get("ports") != ports):
        return None
    registered = json.loads((folder / (stem + "-source.json")).read_bytes())
    closed = json.loads((folder / (stem + "-closed.json")).read_bytes())
    if (closed != dict(registered, returncode=0, size=source["size"], sha256=source["sha256"])
            or source != dict(closed, transferred=True) or type(closed["returncode"]) is not int):
        return None
    body = (folder / source["local"]).read_bytes()
    if len(body) != closed["size"] or hashlib.sha256(body).hexdigest() != closed["sha256"]:
        return None
    rate, channels = wavmeasure.decode_wav(body, source["local"], expected_channels=3, complete_seconds=10, jack_pcm16=True)
    if (len(channels) != 3 or rate != take.get("rate") or take.get("frames") != 10 * rate
            or any(len(ch) != take["frames"] for ch in channels)):
        return None
    marker = toggle_frames.marker_blocks(channels[2], ident)
    if not marker or marker != take["frame_clock"]["marker"]:
        return None
    return rate, channels[:2]


def placements(folder, out):
    import section16
    take = out.get("large_reference")
    if not isinstance(take, dict) or folder is None:
        return []
    session = out.get("fdn_capture") or {}
    try:
        case = session.get("capture")
        if (not isinstance(case, str) or not re.fullmatch("[0-9a-f]{32}", case)
                or any(not session.get(k) or take.get(k) != session[k] for k in ("unit", "commit"))
                or take.get("frame_clock", {}).get("cleanup_error")):
            return []
        action = judge.toggle_action_bounds(take, "large", case)
        if not action or take["id"] == case:
            return []
        recording = verified_recording(folder, take)
        bounds = toggle_frames.event_frames(take, "reference")
        if not recording or not bounds:
            return []
        rate, music = recording
        lo, hi = bounds["stop"]
        if hi / rate < action[0] or lo / rate > action[1]:
            return []
        readings = section16.stereo_tails(music, rate)
    except (OSError, ValueError, KeyError, TypeError, IndexError, AttributeError, struct.error):
        return []
    results = []
    for side, (row, reading) in enumerate(zip((out, out.get("right_channel") or {}), readings)):
        size = row.get("size") or {}
        expected = {"tail_at_size_s": reading.get("tail_s"), "reference_cut": reading.get("cut"),
                    "large_after": reading.get("after"), "large_fall_s": reading.get("fall_s"),
                    "large_channel": side, "large_capture": take["id"]}
        fall = reading.get("fall_s")
        if (fall is None or any(size.get(k) != value for k, value in expected.items())
                or type(size.get("large_channel")) is not int):
            results.append({})
            continue
        # fall_start returns an integer window offset divided by rate. Round it
        # back to its exact frame (4.1 * 48000 is just below 196800).
        first = round(fall * rate)
        end = first + max(1, int(rate * wavmeasure.FALL_WINDOW_MS / 1000))
        if end <= lo:
            placement = "before stop"
        elif first >= hi:
            placement = "after stop"
        else:
            placement = "overlaps stop interval"
        detail = "ordinary 0.8 WAV fall %.3f s, %s (stop frames %d–%d)" % (fall, placement, lo, hi)
        result = {"placement": placement, "detail": detail}
        if reading.get("tail_s") is not None:
            trace = reading["after"]["trace"]
            reached = next(i for i, level in enumerate(trace["levels_dbfs"]) if level < trace["reference_dbfs"] - 40)
            # tail() sliced at int(fall * rate); report its actual sample.
            crossing = int(fall * rate) + reached * round(trace["step_s"] * rate)
            result["detail"] += ", acoustic -40 dB crossing at WAV %.5f s" % (crossing / rate)
            if placement == "after stop":
                result["detail"] += ", stop to -40 dB %.5f–%.5f s" % ((crossing - hi) / rate, (crossing - lo) / rate)
        results.append(result)
    return results


def verdict(rig, out):
    path = getattr(rig, "out", None)
    return judge.reverb_moves(out, placements(Path(path) / "16" if isinstance(path, (str, Path)) else None, out))
