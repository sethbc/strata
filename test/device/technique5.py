"""Proof of raw vport input and submitted LED frames on norns (technique 5)."""
import math
import os
import re
import secrets
import time

import judge
import norns
import screens

HERE = os.path.dirname(os.path.abspath(__file__))
SECTION = "proof5"
FIXTURES = (("grid", 16, 16, "256"), ("grid", 16, 8, "128h"), ("grid", 8, 16, "128v"),
            ("grid", 8, 8, "64"), ("arc", 64, 4, "arc4"))


def marker_proof(kind, width, height, records):
    """Independently reconstruct the asymmetric marker, dropped write and all-off frames."""
    if [r["label"] for r in records] != ["marker", "broken_marker", "dark"]:
        return False
    previous = 0
    for record in records:
        rows = [list("0" * width) for _ in range(height)]
        if record["label"] != "dark":
            rows[-1][56 if kind == "arc" else width - 2] = "d"
            if record["label"] == "marker":
                rows[0][1] = "7"
        if record["seq"] <= previous or record["rows"] != ["".join(row) for row in rows]:
            return False
        previous = record["seq"]
    return True


def recovery_proof(summary, mode):
    reason = "injected_partial_attach_failure" if mode == "partial" else "watchdog_expired"
    return (summary.get("status") == "failed" and summary.get("restored") == "true"
            and summary.get("layout") == "128h" and summary.get("events") == "0"
            and summary.get("marks") == ("0" if mode == "partial" else "3")
            and reason in summary.get("error", "") and "ports_changed" not in summary["error"])


def input_proof(events):
    previous = -math.inf
    for e in events:
        if not (e["deliveries"] == 1 and previous <= e["started"] <= e["ended"]
                and math.isfinite(e["ended"])):
            return False
        previous = e["ended"]
    return bool(events)


def protocol(kind, width, height):
    """Input edges between named observations in the user-facing layout coordinates."""
    if kind == "arc":
        turns = [("arc_mid", []), ("arc_max", [("delta", 1, 1024)]), ("arc_min", [("delta", 1, -1024)])]
        down, up = ("key", 1, 1), ("key", 1, 0)
        for prefix in ("voice", "seq"):
            turns.extend([(prefix+"_before", []), (prefix+"_press", [down]), (prefix+"_release", [up]),
                          (prefix+"_restored", [down, up])])
        return turns
    small = (width, height) == (8, 8)

    def edges(x, y, *states):
        if (width, height) == (8, 16):
            x, y = y, x
        return [(str(x), y, z) for z in states]

    step = lambda *states: edges(3, 2, *states)
    nv = lambda *states: edges(1, 8, *states)
    roll = 1 if small else 9
    cases = [("withheld_release", step(1)), ("tap_on", step(0)), ("tap_off", step(1, 0))]
    before_hold = []
    if small:
        cases.extend([("chooser", nv(1)), ("half_right", edges(1, 2, 1, 0)+nv(0)),
                      ("right_tap_on", step(1, 0)), ("right_tap_off", step(1, 0))])
        before_hold = nv(1)+edges(1, 1, 1, 0)+nv(0)
    select_roll = nv(1)+edges(6, 4, 1, 0)+nv(0) if small else edges(8, 8, 1, 0, 1, 0)
    cases.extend([("hold_open", before_hold+step(1)), ("hold_closed", step(0)),
                  ("loop_on", step(1)+edges(5, 2, 1)), ("loop_off", edges(5, 2, 0)+step(0)),
                  ("roll_one", select_roll+edges(roll, 2, 1)), ("roll_two", edges(roll+1, 2, 1)),
                  ("roll_drop_first", edges(roll, 2, 0)), ("roll_off", edges(roll+1, 2, 0))])
    return cases


def observed_protocol(kind, width, height, frames, events):
    expected = protocol(kind, width, height)
    if len(frames) != len(expected) or not input_proof(events):
        return False
    position, seq, mark_time = 0, 0, -math.inf
    for frame, (label, edges) in zip(frames, expected):
        if frame["label"] != label or frame["inputs"] != position + len(edges):
            return False
        portion = events[position:frame["inputs"]]
        if [(e["a"], e["b"], e["c"]) for e in portion] != edges:
            return False
        if any(not (mark_time <= e["started"] <= e["ended"] <= frame["time"]) for e in portion):
            return False
        # Arc button-up is ignored; it can legitimately leave the last refresh on display.
        may_repeat = kind == "arc" and label.endswith(("_release", "_before"))
        if frame["seq"] < seq or (frame["seq"] == seq and not may_repeat):
            return False
        if (not (math.isfinite(frame["time"]) and mark_time <= frame["time"]
                 and 0 <= frame["refreshed"] <= frame["time"]) or
                (not may_repeat and portion and frame["refreshed"] < portion[-1]["started"]
                 and label not in ("voice_restored", "seq_restored"))):
            return False
        if label == "loop_on" and portion[-1]["started"] - portion[0]["started"] >= 0.3:
            return False
        position, seq, mark_time = frame["inputs"], frame["seq"], frame["time"]
    return position == len(events)


def gesture_proof(kind, width, height, frames, events):
    """Read marked states and levels independently from the recorded digital frames."""
    if not frames:
        return False
    by_label = {r["label"]: r for r in frames}
    if len(by_label) != len(frames):
        return False

    def value(label, field):
        return float(by_label[label][field])

    def led(label, x, y):
        assert 1 <= x <= width and 1 <= y <= height
        return int(by_label[label]["rows"][y - 1][x - 1], 16)

    def fresh(a, b):
        first, second = by_label[a], by_label[b]
        return first["seq"] < second["seq"] and first["time"] <= second["refreshed"]

    try:
        if not observed_protocol(kind, width, height, frames, events):
            return False
        if kind == "arc":
            marks = ["arc_min", "arc_mid", "arc_max"]
            levels = [sum(led(label, x, 1) > 0 for x in range(1, 65)) for label in marks]
            if not (levels[0] == 0 < levels[1] < levels[2] and levels[2] >= 63
                    and [value(k, "density") for k in marks] == [0.1, 1, 2]
                    and fresh("arc_mid", "arc_max") and fresh("arc_max", "arc_min")):
                return False
            for prefix, field in (("voice", "active"), ("seq", "playing")):
                before, down, up, after = (by_label[prefix + "_" + k][field]
                                           for k in ("before", "press", "release", "restored"))
                if before not in ("true", "false") or before != after or down not in ("true", "false") or down == before or down != up:
                    return False
            return True
        vertical, small = (width, height) == (8, 16), (width, height) == (8, 8)
        x, y = (2, 3) if vertical else (3, 2)
        taps = [("withheld_release", 3, 0), ("tap_on", 3, 15), ("tap_off", 3, 0)]
        if small:
            taps += [("right_tap_on", 11, 15), ("right_tap_off", 11, 0)]
            if not (value("half_right", "half") == 2 and led("chooser", 1, 1) == 15
                    and led("chooser", 1, 2) == 4 and led("half_right", 1, 8) > 0):
                return False
        for label, step, level in taps:
            if (value(label, "step") != step or value(label, "level") != level
                    or (led(label, x, y) != 15 if level else led(label, x, y) > 1)):
                return False
        if vertical and led("tap_on", 3, 2) != led("tap_off", 3, 2):
            return False
        if not (fresh("withheld_release", "tap_on") and fresh("tap_on", "tap_off")
                and value("hold_open", "editor_step") == 3 and value("hold_closed", "editor_step") == 0):
            return False
        last = int(by_label["hold_open"]["inputs"]) - 1
        down = events[last]
        if not (last >= 0 and (down["a"], down["b"], down["c"]) == (str(x), y, 1)
                and by_label["hold_open"]["time"] - down["started"] >= 0.3):
            return False
        for label, lo, hi, level in [("loop_on", 3, 5, 2), ("loop_off", 0, 0, 15)]:
            if not (value(label, "lo") == lo and value(label, "hi") == hi and value(label, "step_hits") > 0
                    and led(label, int(value(label, "outside_x")), int(value(label, "outside_y"))) == level):
                return False
        for label, rate in [("roll_one", 1), ("roll_two", 2), ("roll_drop_first", 2), ("roll_off", 0)]:
            if value(label, "rate") != rate:
                return False
            for ring in (1, 2):
                key = "r%d" % ring
                if led(label, int(value(label, key+"x")), int(value(label, key+"y"))) != (15 if rate == ring else 4):
                    return False
        return True
    except (KeyError, ValueError, IndexError, AssertionError):
        return False


def fields(line, kind):
    words = line.split()
    if words[:2] != ["rig:", kind]:
        raise ValueError("invalid " + kind + " report")
    return dict(word.split("=", 1) for word in words[2:])


def read_records(device, token, total):
    """The websocket can split output. Each batch must have its full set of numbered rows."""
    if not 0 <= total <= 640:
        raise ValueError("invalid record count")
    records = []
    for start in range(1, total + 1, 8):
        end = min(start + 7, total)
        prefix = "proof5-%s-" % token
        done = prefix + "end-" + str(end)
        command = ('for i=%d,%d do print("%s"..i.." "..rig_vport5.line("%s",i)) end\nprint("%s")'
                   % (start, end, prefix, token, done))
        lines = device.lua(command, wait=10, until=done).splitlines()
        batch = [line[len(prefix):] for line in lines if line.startswith(prefix) and line != done]
        if done not in lines or len(batch) != end-start+1:
            raise ValueError("incomplete proof frame transfer")
        for n, line in enumerate(batch, start):
            index, record = line.split(" ", 1)
            if str(n) != index:
                raise ValueError("out of order proof record")
            records.append(record)
    return records


def collect(rig, kind, width, height, layout, mode):
    token = secrets.token_hex(12)
    q = norns.lua_quote(token)
    packet = {"kind": kind, "cols": width, "rows": height, "mode": mode, "token": token,
              "frames": [], "inputs": [], "proved": False}
    device = rig.device
    receipt = {"token": token, "layout": layout, "mode": mode, "state": "requested"}
    rig.write_json_atomic("proof5-owner.json", receipt)
    try:
        response = device.lua_value('rig_vport5.start(%s,"%s",%d,%d,"%s")' % (q, kind, width, height, mode))
        if response != "running":
            raise ValueError("could not start fixture: " + response)
        # The abandoned-connection control gets no host calls until after its watchdog.
        if mode == "abandon":
            time.sleep(1)
        deadline = time.monotonic() + 65
        while device.lua_value("rig_vport5.result(%s).status" % q) == "running":
            if time.monotonic() >= deadline:
                raise ValueError("fixture exceeded watchdog deadline")
            time.sleep(0.25)
        summary = fields(device.lua_value("rig_vport5.summary(%s)" % q), "fixture")
        packet["summary"] = summary
        marks, count = int(summary["marks"]), int(summary["events"])
        raw = read_records(device, token, marks + count)
        for line in raw[:marks]:
            row = fields(line, "frame")
            row["rows"] = row["rows"].split("/")
            if not (len(row["rows"]) == height and all(re.fullmatch("[0-9a-f]{%d}" % width, r)
                                                        for r in row["rows"])
                    and re.fullmatch("[a-z0-9_]+", row["label"])):
                raise ValueError("invalid frame dimensions, levels or label")
            for key in ("time", "refreshed"):
                row[key] = float(row[key])
            for key in ("seq", "inputs"):
                row[key] = int(row[key])
            if not (0 <= row["inputs"] <= count and row["seq"] > 0
                    and math.isfinite(row["time"]) and 0 <= row["refreshed"] <= row["time"]):
                raise ValueError("invalid frame time or sequence")
            packet["frames"].append(row)
            name = "%s-%s-%03d-%s.png" % (layout, token, len(packet["frames"]), row["label"])
            pixels = [[int(c, 16) for c in r] for r in row["rows"]]
            screens.write_png(rig.evidence_path(SECTION, name), screens.scale(pixels, 5))
            row["png"] = name
        for line in raw[marks:]:
            row = fields(line, "input")
            for key in ("b", "c", "deliveries"):
                row[key] = int(row[key])
            for key in ("started", "ended"):
                row[key] = float(row[key])
            packet["inputs"].append(row)
        if mode != "gestures":
            packet["proved"] = (recovery_proof(summary, mode) and
                                (mode == "partial" or marker_proof(kind, width, height, packet["frames"])))
        else:
            packet["proved"] = (summary.get("status") == "done" and summary.get("restored") == "true"
                                and summary.get("layout") == layout
                                and marker_proof(kind, width, height, packet["frames"][:3])
                                and gesture_proof(kind, width, height, packet["frames"][3:], packet["inputs"]))
    except (ValueError, KeyError, norns.RigError, OSError) as exc:
        packet["failure"] = str(exc)
    finally:
        # A lost start/stop reply can follow a successful send. Cleanup only our token.
        try:
            if device.lua_value("rig_vport5.stop(%s)" % q) not in ("done", "failed"):
                raise ValueError("no terminal stop reply")
            packet["cleanup_confirmed"] = device.lua_value("rig_vport5.result(%s).restored" % q) == "true"
        except (ValueError, norns.RigError, OSError) as exc:
            packet["cleanup_confirmed"] = False
            packet["cleanup_error"] = str(exc)
        packet["proved"] = packet["proved"] and packet["cleanup_confirmed"]
        rig.save_json(SECTION, "%s-%s-%s" % (layout, mode, token), packet)
        if packet["cleanup_confirmed"]:
            rig.write_json_atomic("proof5-owner.json", dict(receipt, state="finished"))
    return packet


def recover(rig):
    """A killed process may leave a pending receipt even after the device watchdog restored it."""
    previous = rig.read_json("proof5-owner.json", {}) or {}
    busy = rig.device.lua_value("rig_vport5 and rig_vport5.busy() or false") == "true"
    if previous.get("state") != "requested":
        if busy:
            raise norns.RigError("unowned active vport fixture")
        return
    token = previous["token"]
    if not re.fullmatch("[a-f0-9]{24}", token):
        raise norns.RigError("unreadable vport fixture token")
    q = norns.lua_quote(token)
    same = rig.device.lua_value("rig_vport5 and rig_vport5.owns(%s) or false" % q) == "true"
    if not same and busy:
        raise norns.RigError("active vport fixture differs from saved owner")
    evidence = dict(previous, state="interrupted", confirmed=False)
    if same:
        rig.device.lua_value("rig_vport5.stop(%s)" % q)
        summary = fields(rig.device.lua_value("rig_vport5.summary(%s)" % q), "fixture")
        evidence.update(summary=summary, confirmed=summary.get("restored") == "true")
    rig.save_json(SECTION, "recovery-" + token, evidence)
    if same and not evidence["confirmed"]:
        raise norns.RigError("prior vport fixture still owns cleanup: " + token)
    rig.write_json_atomic("proof5-owner.json", evidence)


def proof(rig):
    expected = rig.read_json("expected.json", {})
    if not expected.get("set_aside"):
        raise norns.RigError("proof5 needs the rig's isolated Strata data window")
    out = {"commit": expected["commit"], "fixtures": [], "proved": False}
    rig.listen(SECTION)
    try:
        # Refuse an unfinished proof instead of replacing its cleanup implementation.
        recover(rig)
        for name, module in (("technique5.lua", "rig_vport5"), ("vport_gestures.lua", "rig_vport_gestures")):
            rig.device.lua_value("(function() strata_file=nil return true end)()")
            rig.device.lua_file(os.path.join(HERE, name))
            if rig.device.lua_value("strata_file ~= nil and strata_file == "+module) != "true":
                raise norns.RigError("could not install "+name)
        out["norns"] = rig.device.lua_value("norns.version.update")
        for mode, fixture in ([("partial", FIXTURES[1]), ("abandon", FIXTURES[1])]
                              + [("gestures", f) for f in FIXTURES]):
            kind, w, h, layout = fixture
            p = collect(rig, kind, w, h, layout, mode)
            out["fixtures"].append({"file": "%s-%s-%s.json" % (layout, mode, p["token"]), "proved": p["proved"]})
            if not p["proved"]:
                break
    finally:
        out["consoles"], out["faults"] = rig.quiet(out)
        gaps = judge.console_gaps(out)
        out["proved"] = (len(out["fixtures"]) == 7 and all(f["proved"] for f in out["fixtures"])
                         and not gaps and not out["faults"])
        rig.save_json(SECTION, "technique5-proof", out)
    rig.log("technique 5 digital input and LED frames: %s; %s" % (
        "proved" if out["proved"] else "NOT proved", judge.faults_text(out["faults"], gaps)))
    return 0 if out["proved"] else 1
