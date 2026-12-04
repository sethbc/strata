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
        row.setdefault("size", {}).update(size_reading(reading, reading.get("capture"), reading.get("channel")))


def verified_recording(folder, take, *, with_marker=False):
    """Use the acquisition's independently closed bytes, not a newer rm-tail file."""
    from rig import ENGINE_OUT
    ident = take.get("id")
    if not isinstance(ident, str) or not re.fullmatch("[0-9a-f]{32}", ident):
        return None
    stem = "rm-tail-" + ident
    source = take["raw"]
    ports = take.get("ports")
    if ports not in (list(ENGINE_OUT), [*ENGINE_OUT, "strata16-" + ident[:16] + ":frames"]):
        return None
    if (source.get("name") != "rm-tail" or source.get("id") != ident or source.get("case") != take.get("case")
            or source.get("unit") != take.get("unit") or source.get("commit") != take.get("commit")
            or not isinstance(source.get("target"), str) or source["target"].rpartition("@")[2] != take["unit"]
            or source.get("seconds") != 10 or source.get("local") != stem + ".wav"
            or source.get("transferred") is not True or source.get("ports") != ports):
        return None
    registered = json.loads((folder / (stem + "-source.json")).read_bytes())
    closed = json.loads((folder / (stem + "-closed.json")).read_bytes())
    if (closed != dict(registered, returncode=0, size=source["size"], sha256=source["sha256"])
            or source != dict(closed, transferred=True) or type(closed["returncode"]) is not int):
        return None
    body = (folder / source["local"]).read_bytes()
    if len(body) != closed["size"] or hashlib.sha256(body).hexdigest() != closed["sha256"]:
        return None
    rate, channels = wavmeasure.decode_wav(body, source["local"], expected_channels=len(ports),
                                          complete_seconds=10, jack_pcm16=True)
    return rate, channels if with_marker else channels[:2]


def size_reading(reading, capture, channel):
    return {"tail_at_size_s": reading.get("tail_s"), "reference_cut": reading.get("cut"),
            "large_after": reading.get("after"), "large_fall_s": reading.get("fall_s"),
            "large_capture": capture, "large_channel": channel}


def stop_frames(take, rate, channels):
    # Unplaced commands can still have an intact recording of the two engine returns.
    try:
        clock = take.get("frame_clock") or {}
        if (len(channels) != 3 or take.get("rate") != rate or take.get("frames") != len(channels[0])
                or clock.get("cleanup_error")):
            return None
        marker = toggle_frames.marker_blocks(channels[2], take["id"])
        if not marker or marker != clock.get("marker"):
            return None
        action = judge.toggle_action_bounds(take, "large", take["case"])
        bounds = toggle_frames.event_frames(take, "reference")
        if action and bounds:
            lo, hi = bounds["stop"]
            if hi / rate >= action[0] and lo / rate <= action[1]:
                return lo, hi
    except (ValueError, KeyError, TypeError, IndexError, AttributeError):
        return None


def registered_case(folder, case):
    # Older versions of the summary can share a folder with another acquisition.
    if folder is None or not isinstance(case, str):
        return False
    for path in folder.glob("rm-tail-*.json"):
        if not re.fullmatch(r"rm-tail-[0-9a-f]{32}-(source|closed)\.json", path.name):
            continue
        try:
            receipt = json.loads(path.read_bytes())
            if isinstance(receipt, dict) and receipt.get("case") == case:
                return True
        except (OSError, ValueError):
            continue
    return False


def placements(folder, out):
    import section16
    take = out.get("large_reference")
    right = out.get("right_channel")
    rows = (out, right if isinstance(right, dict) else {})
    sizes = [row["size"] if isinstance(row.get("size"), dict) else {} for row in rows]
    session = out.get("fdn_capture") or {}
    if ("large_reference" not in out
            and not any({"large_capture", "large_channel", "large_fall_s"}.intersection(size) for size in sizes)
            and not registered_case(folder, session.get("capture"))):
        return []  # Historical summaries predate owned large-reference recordings.

    def unread(reason):
        return [{"size": size_reading({}, None, side), "detail": "ordinary 0.8 source " + reason}
                for side in range(2)]

    if not isinstance(take, dict) or folder is None or not isinstance(take.get("raw"), dict):
        return unread("missing its recording or receipt")

    try:
        case = session.get("capture")
        if (not isinstance(case, str) or not re.fullmatch("[0-9a-f]{32}", case) or take.get("case") != case
                or take.get("id") == case or take.get("wav") != "rm-tail.wav"
                or any(not session.get(k) or take.get(k) != session[k] for k in ("unit", "commit"))):
            return unread("rejected: recording identity differs from this case")
        recording = verified_recording(folder, take, with_marker=True)
        if not recording:
            return unread("rejected: recording or receipt differs from its registered source")
        rate, channels = recording
        readings = section16.stereo_tails(channels[:2], rate)
    except FileNotFoundError as error:
        return unread("missing " + Path(error.filename).name)
    except (OSError, ValueError, KeyError, TypeError, IndexError, AttributeError, struct.error) as error:
        return unread("rejected: " + str(error))

    bounds = stop_frames(take, rate, channels)
    results = []
    for side, (size, reading) in enumerate(zip(sizes, readings)):
        observed = size_reading(reading, take["id"], side)
        result = {"size": observed}
        results.append(result)
        differences = [key for key, value in observed.items()
                       if key not in size or size[key] != value or type(size[key]) is not type(value)]
        if differences:
            result["detail"] = "cached ordinary 0.8 reading differs from its WAV (" + ", ".join(differences) + ")"
            continue
        fall = reading.get("fall_s")
        if fall is None or not bounds:
            continue
        lo, hi = bounds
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
        result.update(placement=placement, detail=detail)
        if reading.get("tail_s") is not None:
            trace = reading["after"]["trace"]
            reached = next(i for i, level in enumerate(trace["levels_dbfs"]) if level < trace["reference_dbfs"] - 40)
            # tail() sliced at int(fall * rate); report its actual sample.
            crossing = int(fall * rate) + reached * round(trace["step_s"] * rate)
            result["detail"] += ", acoustic -40 dB crossing at WAV %.5f s" % (crossing / rate)
            if placement == "after stop":
                result["detail"] += ", stop to -40 dB %.5f–%.5f s" % ((crossing - hi) / rate, (crossing - lo) / rate)
    return results


def verdict(rig, out):
    path = getattr(rig, "out", None)
    return judge.reverb_moves(out, placements(Path(path) / "16" if isinstance(path, (str, Path)) else None, out))
