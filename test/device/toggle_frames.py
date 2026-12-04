"""Locate the ninth voice stop and tenth FDN release in the recorded stereo WAV."""
from contextlib import ExitStack, contextmanager
import json
import math
from pathlib import Path
import re
import subprocess

import norns
import wavmeasure


def marker_blocks(channel, tag):
    """Decode the private JACK channel. Each block header carries the full take ID and a frame counter."""
    if not isinstance(tag, str) or not re.fullmatch(r"[0-9a-f]{32}", tag):
        return None
    blocks = []
    for i, sample in enumerate(channel):
        if abs(sample + .75) > .00004:
            continue
        payload = channel[i + 1:i + 21]
        if len(payload) != 20:
            break  # jack_rec may stop partway through the last header
        encoded = [round((v - .125) * 512) for v in payload]
        if any(not 0 <= b <= 255 or abs(v - (.125 + b / 512)) > .00004 for b, v in zip(encoded, payload)):
            return None
        data = bytes(encoded)
        if data[:16].hex() != tag:
            return None
        blocks.append([i, int.from_bytes(data[16:], "big")])
    return {"id": tag, "blocks": blocks} if blocks else None


def frame_origin(capture, marker, record):
    frames, rate, nodes = (capture.get(k) for k in ("frames", "rate", "server_nodes"))
    period = record.get("period")
    tag = capture.get("id")
    if (not isinstance(tag, str) or not re.fullmatch(r"[0-9a-f]{32}", tag)
            or capture.get("id") != marker.get("id") or capture["id"] != record.get("id")
            or not isinstance(nodes, list) or len(nodes) != 2 or nodes[0] == nodes[1]
            or not all(type(n) is int and n > 0 for n in nodes) or nodes != record.get("nodes")
            or not all(type(n) is int for n in record["nodes"])
            or type(capture.get("fdn_after")) is not int or capture["fdn_after"] != nodes[1]
            or type(rate) is not int or rate <= 0 or type(record.get("rate")) is not int or rate != record["rate"]
            or type(frames) is not int or frames <= 0 or record.get("error")
            or type(period) is not int or period < 21 or type(record.get("xruns")) is not int or record["xruns"] != 0):
        return None
    blocks = marker.get("blocks")
    if not isinstance(blocks, list) or len(blocks) < 2:
        return None
    if any(not isinstance(b, list) or len(b) != 2 or any(type(k) is not int or k < 0 for k in b) for b in blocks):
        return None
    start, counter = blocks[0]
    end = blocks[-1][0]
    # The recorder joins JACK ports successively. Allow at most the existing
    # late-port allowance plus one partial block, and one incomplete header at the end.
    if start > wavmeasure.LATE_PORT_FRAMES + period or not 21 <= frames - end < period + 21:
        return None
    if any(b != [start + i * period, counter + i * period] for i, b in enumerate(blocks)):
        return None
    return counter - start


def ordered_observations(rows):
    if not isinstance(rows, list):
        return False
    last_reply = 0
    for row in rows:
        if (not isinstance(row, list) or len(row) != 3 or not all(type(n) is int for n in row)
                or not last_reply <= row[0] <= row[1] or row[2] not in (0, 1)):
            return False
        last_reply = row[1]
    return True


def transition_frames(observations, origin, frames, period, expected):
    """Bound a change from the last old read's send to the first new read's reply.
    Pad one JACK cycle on each side for the ordering of clients in a graph cycle."""
    if not isinstance(observations, list):
        return None
    transitions, states = [], []
    previous, first_reply = None, None
    for row in observations:
        if row[0] - origin - period < 0 or row[1] - origin + period > frames:
            continue
        if first_reply is None:
            first_reply = row[1] - origin + period
        if not states or row[2] != states[-1]:
            if previous is not None:
                transitions.append([previous[0] - origin - period, row[1] - origin + period])
            states.append(row[2])
        previous = row
    if states == expected:
        return transitions, first_reply, previous[0] - origin - period


def recorded_origin(capture):
    clock = capture.get("frame_clock")
    if capture.get("timing_method") != "JACK frame marker" or not isinstance(clock, dict) or clock.get("error"):
        return None
    marker, record = clock.get("marker"), clock.get("record")
    if not isinstance(marker, dict) or not isinstance(record, dict):
        return None
    # The observer runs before and after jack_rec. Only frames inside the
    # take bound an event, but every reply must precede the next request.
    streams = record.get("observations")
    if not isinstance(streams, dict) or not all(ordered_observations(rows) for rows in streams.values()):
        return None
    return frame_origin(capture, marker, record)


def event_frames(capture, leg):
    origin = recorded_origin(capture)
    if origin is None:
        return None
    record = capture["frame_clock"]["record"]
    observations = record.get("observations")
    if not isinstance(observations, dict):
        return None
    args = (origin, capture["frames"], record["period"])
    gate = transition_frames(observations.get("gate"), *args, [1, 0])
    release = leg == "released"
    frozen = transition_frames(observations.get("frozen"), *args, [i % 2 for i in range(11)] if release else [0])
    if not gate or frozen is None:
        return None
    stop = gate[0][0]
    changes, first, last = frozen
    if first > stop[0] or last < stop[1]:
        return None
    if not release:
        return {"stop": stop}
    # The script stops the voice alongside toggle nine. Their intervals can
    # overlap, but the eighth and tenth must be distinguishable from the stop.
    if stop[0] < changes[7][1] or stop[1] < changes[8][0] or stop[1] >= changes[9][0]:
        return None
    return {"stop": stop, "release": changes[9]}


def fall_placement(fall, rate, bounds):
    first = int(fall * rate)
    end = math.ceil(fall * rate) + max(1, int(rate * wavmeasure.FALL_WINDOW_MS / 1000))
    if end <= bounds["stop"][0]:
        return "before stop"
    if first < bounds["stop"][1]:
        return "overlaps stop interval"
    if "release" not in bounds:
        return "after stop"
    if end <= bounds["release"][0]:
        return "after stop, before release"
    return "after release" if first >= bounds["release"][1] else "overlaps release interval"


CAPTURE_ERRORS = (OSError, ValueError, subprocess.TimeoutExpired, norns.RigError)


def retire(rig, folder, launched, clock):
    """Only remove the directory after a launched observer confirms its exit."""
    if launched:
        raw = rig.device.ssh("cd %s && touch stop && for i in $(seq 1 50); do test -f done && break; "
                             "sleep .05; done; test -f done && { tail -n 1 stream 2>/dev/null || echo null; }" % folder)
        try:
            clock["record"] = json.loads(raw)
        except ValueError:
            clock["error"] = "unread device timing receipt"
    rig.device.ssh("cd %s && rm -f -- stop stream done log probe.py && cd .. && rmdir %s" %
                   (folder, folder.rsplit("/", 1)[1]))
    clock.pop("recovery_folder", None)


def observer_exit(clock, field, action):
    """Record a cleanup failure. ExitStack supplies the exception already in flight."""
    def finish(exc_type, exc, traceback):
        try:
            action()
        except BaseException as error:
            name = type(error).__name__
            clock[field] = f"{name}: {error}" if str(error) else name
            if field == "fdn_after_error":
                clock["error"] = clock[field]
            if exc_type is None and not isinstance(error, CAPTURE_ERRORS):
                raise
    return finish


@contextmanager
def observe(rig, capture):
    """The port is connected only to jack_rec. An unavailable probe leaves an ordinary stereo take."""
    capture["timing_method"] = "JACK frame marker"
    clock = capture["frame_clock"] = {}
    tag = capture["id"]
    folder = norns.RIG_AUDIO + "/strata16-frame-" + tag
    launched = False
    port = None
    with ExitStack() as cleanup:
        try:
            info = rig.device.sc_value(r"""{ var e=Crone.engine, v=e.synths[e.voiceKey(0)], r=e.synths[\reverb];
                [e.context.server.addr.port,v.nodeID,r.nodeID,v.defName,r.defName].join(" ") }.value""").split()
            if len(info) != 5 or info[3:] != ["strataSaw", "strataReverbFDN"]:
                raise ValueError("expected a live saw and FDN")
            server, voice, fdn = map(int, info[:3])
            if not (0 < server < 65536 and voice > 0 and fdn > 0 and voice != fdn):
                raise ValueError("unread server or node identifier")
            capture["server_nodes"] = [voice, fdn]
            clock["recovery_folder"] = folder
            rig.device.ssh("mkdir " + folder)
            cleanup.push(observer_exit(clock, "cleanup_error", lambda: retire(rig, folder, launched, clock)))
            rig.device.send(str(Path(__file__).with_name("toggle_frame_probe.py")), folder + "/probe.py")
            launched = True  # A lost SSH acknowledgement can still leave the process running.
            rig.device.ssh("(cd %s && timeout 55 python3 -u probe.py %s %d %d %d >stream 2>log; echo $? >done) "
                           "</dev/null >/dev/null 2>&1 &" % (folder, tag, server, voice, fdn))
            ready = rig.device.ssh("cd %s && for i in $(seq 1 60); do test -s stream && break; "
                                   "test -f done && break; sleep .05; done; sed -n '1p' stream" % folder).strip()
            if ready != "strata16-" + tag[:16] + ":frames":
                raise ValueError("private clock port unread")
            port = ready
        except CAPTURE_ERRORS as error:
            clock["error"] = str(error)
        if port:
            capture.pop("fdn_after", None)

            def read_fdn():
                capture["fdn_after"] = int(rig.device.sc_value(r"Crone.engine.synths[\reverb].nodeID"))

            cleanup.push(observer_exit(clock, "fdn_after_error", read_fdn))
        yield port
