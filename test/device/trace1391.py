"""#1391 and #1420 on the device: where engine commands and the server's
replies are lost, and what sclang was doing then. A trace captures every
UDP datagram into and out of sclang's socket (port 57120) on the device's
loopback with tcpdump (before the socket: a datagram the socket drops is
captured too), samples the socket's queue and drop counter from
/proc/net/udp every half millisecond, and records in sclang, for every
message it handles, when it was read from the socket and when its handler
began, and for every engine command when its handler ended. The three are
on the device's one wall clock. Each step is a function of a Rig (rig.py),
registered in sections.STEPS. See docs/notes/test-harness/device-rig.md
(#1391's socket trace).
"""
from collections import Counter
import os
import re
import struct
import time
import uuid

import norns

SECTION = "1391"
SCLANG_PORT, SERVER_PORT, MATRON_PORT = 57120, 57110, 8888
WINDOW_S = 0.02  # the gate's window (ENGINE_GATE.window_seconds)
# scsynth's command numbers (SuperCollider's SC_OSC_Commands.h) sclang sends
# in place of an address
SERVER_COMMANDS = {9: "/s_new", 11: "/n_free", 12: "/n_run", 15: "/n_set", 18: "/n_before", 19: "/n_after",
                   21: "/g_new", 22: "/g_head", 23: "/g_tail", 52: "/sync", 58: "/error", 62: "/n_order"}


# ------------------------------------------------------------ reading a trace
def _string(data, at):
    end = data.index(b"\0", at)
    return data[at:end].decode("utf-8", "replace"), at + ((end - at) // 4 + 1) * 4


def osc_message(data):
    """(path, args) of an OSC message, or ("#bundle", [(path, args), ...]);
    a message cut short (the capture's length) keeps the arguments it has;
    (None, []) for what is not OSC."""
    try:
        if data.startswith(b"#bundle\0"):
            out, at = [], 16
            while at + 4 <= len(data):
                size = struct.unpack(">i", data[at:at + 4])[0]
                out.append(osc_message(data[at + 4:at + 4 + size]))
                at += 4 + size
            return "#bundle", out
        if len(data) >= 8 and data[:3] == b"\0\0\0" and data[3] in SERVER_COMMANDS:
            # a server command sent by its number (sclang's Synth.newMsg is [9, ...])
            path, at = SERVER_COMMANDS[data[3]], 4
        else:
            path, at = _string(data, 0)
        if not path.startswith("/"):
            return None, []
    except (ValueError, struct.error):
        return None, []
    args = []
    try:
        tags, at = _string(data, at)
        for tag in tags[1:]:
            if tag == "i":
                args.append(struct.unpack(">i", data[at:at + 4])[0])
                at += 4
            elif tag == "f":
                args.append(round(struct.unpack(">f", data[at:at + 4])[0], 6))
                at += 4
            elif tag == "s":
                value, at = _string(data, at)
                args.append(value)
            else:
                break
    except (ValueError, struct.error):
        pass
    return path, args


def read_pcap(path):
    """[(time, source port, destination port, payload), ...] of a pcap
    file's UDP datagrams over IPv4 (tcpdump -i lo: Ethernet link type)."""
    with open(path, "rb") as handle:
        data = handle.read()
    magic, _, _, _, _, _, linktype = struct.unpack("<IHHiIII", data[:24])
    if magic != 0xa1b2c3d4 or linktype != 1:
        raise norns.RigError("not a microsecond pcap of Ethernet frames: %s" % path)
    out, at = [], 24
    while at + 16 <= len(data):
        seconds, micros, length, _ = struct.unpack("<IIII", data[at:at + 16])
        frame = data[at + 16:at + 16 + length]
        at += 16 + length
        if len(frame) < 42 or frame[12:14] != b"\x08\x00" or frame[23] != 17:
            continue
        header = (frame[14] & 0x0f) * 4
        sport, dport = struct.unpack(">HH", frame[14 + header:18 + header])
        out.append((seconds + micros / 1e6, sport, dport, frame[22 + header:]))
    return out


def classify(packets, sclang=SCLANG_PORT, server=SERVER_PORT):
    """Each datagram as {t, kind, path, args, key}: kind command (to
    sclang, a /command/), rig (to sclang, the rig's /rig/ markers), reply
    (from the server to sclang), to_server, to_matron (sclang's polls and
    REPL answers) or other; key is (path, first argument) for a message."""
    out = []
    for at, sport, dport, payload in packets:
        path, args = osc_message(payload)
        if dport == sclang and sport == server:
            kind = "reply"
        elif dport == sclang:
            kind = "command" if (path or "").startswith("/command/") else "rig" if (path or "").startswith("/rig/") \
                else "other"
        elif sport == sclang and dport == server:
            kind = "to_server"
        elif sport == sclang:
            kind = "to_matron"
        else:
            kind = "other"
        # sclang's trace keeps a first argument as a whole number, -1 for none
        # or a string (SC_TRACE_ON)
        first = int(args[0]) if path != "#bundle" and args and isinstance(args[0], (int, float)) else -1
        out.append({"t": at, "kind": kind, "path": path, "args": args, "key": (path, first)})
    return out


def per_window(times, start, end, window=WINDOW_S):
    """How many of `times` fall in each window from `start` to `end`."""
    counts = [0] * max(1, int(round((end - start) / window)))
    for at in times:
        index = int((at - start) // window)
        if 0 <= index < len(counts):
            counts[index] += 1
    return counts


def _match_ranges(captured, handled):
    """Earliest and latest complete FIFO matches for every handler. The wire
    arrival must precede the SC read. A matching key anywhere between its
    extremes is feasible: the earliest prefix and latest suffix fit around it."""
    if any(p["t"] > q["t"] for p, q in zip(captured, captured[1:])):
        return None

    def matches(indices, rows):
        for row in rows:
            index = next((i for i in indices if captured[i]["key"] == row["key"]
                          and captured[i]["t"] <= row["read"]), None)
            if index is None:
                break
            yield index

    earliest = list(matches(iter(range(len(captured))), handled))
    if len(earliest) != len(handled):
        return None
    latest = list(matches(reversed(range(len(captured))), reversed(handled)))
    return list(zip(earliest, reversed(latest)))


def _capture_matches(captured, rows, end):
    """SC keeps tracing after tcpdump stops. Only an initial prefix of the
    later reads could still be deliveries of captured, queued datagrams."""
    n = next((i for i, row in enumerate(rows) if row["read"] > end), len(rows))
    if any(row["read"] <= end for row in rows[n:]):
        return None, []
    required = _match_ranges(captured, rows[:n])
    if required is None or n == len(rows):
        return required, []
    start = required[-1][0] + 1 if required else 0
    indices = iter(range(start, len(captured)))
    last = {captured[i]["key"]: i for i in range(start, len(captured))}
    optional = []
    for row in rows[n:]:
        key = row["key"]
        first = next((i for i in indices if captured[i]["key"] == key), None)
        if first is None:
            break  # this handler and everything after it belong outside the pcap
        optional.append((first, last[key]))
    return required, optional


def _certain_losses(keys, ranges):
    # A key can have many overlapping ranges. As each range opens, its
    # latest index also increases. One end per key covers every candidate.
    possible_until = {}
    row = 0
    lost = []
    for i, key in enumerate(keys):
        if row < len(ranges) and ranges[row][0] == i:
            possible_until[key] = ranges[row][1]
            row += 1
        if i > possible_until.get(key, -1):
            lost.append(i)
    return lost


def dropped(captured, received):
    """Indices certainly lost under FIFO key matching, or None if incompatible."""
    ranges = _match_ranges([{"key": k, "t": 0} for k in captured],
                           [{"key": k, "read": 0} for k in received])
    return _certain_losses(captured, ranges) if ranges is not None else None


def parse_rxq(text):
    """The socket sampler's lines: [(time, bytes queued, drops), ...]."""
    out = []
    for line in text.splitlines():
        parts = line.split()
        if len(parts) == 3:
            try:
                out.append((float(parts[0]), int(parts[1]), int(parts[2])))
            except ValueError:
                continue
    return out


def parse_sc_trace(text):
    """sclang's trace (SC_DUMP's lines) on the epoch clock: names by index,
    commands [{name, first, read, start, end}], messages [{key, read,
    entry}]; K lines pair sclang's elapsed time with the wall clock."""
    names, calibration, commands, messages = {}, [], [], []
    rows = []
    for line in text.splitlines():
        parts = line.split(" ", 2) if line.startswith("N ") else line.split()
        if not parts:
            continue
        if parts[0] == "N" and len(parts) == 3:
            names[int(parts[1])] = parts[2]
        elif parts[0] == "K" and len(parts) == 3:
            calibration.append(float(parts[2]) - float(parts[1]))
        elif parts[0] in ("C", "M"):
            rows.append(parts)
    offset = sum(calibration) / len(calibration) if calibration else 0.0
    for parts in rows:
        name, first = names.get(int(float(parts[1])), "?"), int(float(parts[2]))
        if parts[0] == "C" and len(parts) == 6:
            commands.append({"name": name, "first": first, "key": (name, first), "read": float(parts[3]) + offset,
                             "start": float(parts[4]) + offset, "end": float(parts[5]) + offset})
        elif parts[0] == "M" and len(parts) == 5:
            messages.append({"name": name, "first": first, "key": (name, first), "read": float(parts[3]) + offset,
                             "entry": float(parts[4]) + offset})
    return {"names": names, "commands": commands, "messages": messages, "offset": offset}


def handler_stats(commands):
    """Per command name: count, mean, 95th percentile, longest and total
    handler time in ms."""
    by_name = {}
    for command in commands:
        by_name.setdefault(command["name"], []).append((command["end"] - command["start"]) * 1000.0)
    out = {}
    for name, times in by_name.items():
        times.sort()
        out[name] = {"count": len(times), "mean_ms": round(sum(times) / len(times), 4),
                     "p95_ms": round(times[min(len(times) - 1, int(len(times) * 0.95))], 4),
                     "max_ms": round(times[-1], 4), "total_ms": round(sum(times), 4)}
    return out


def busy_by_window(commands, start, end, window=WINDOW_S):
    """The fraction of each window sclang spent in engine command handlers."""
    busy = [0.0] * max(1, int(round((end - start) / window)))
    for command in commands:
        at, finish = command["start"], command["end"]
        index = int((at - start) // window)
        while at < finish:
            # the window's own edge, past `at` whatever the rounding
            # (start + (index + 1) * window can equal `at` at epoch times)
            edge = start + (index + 1) * window
            if edge <= at:
                index += 1
                continue
            edge = min(finish, edge)
            if 0 <= index < len(busy):
                busy[index] += edge - at
            at = edge
            index += 1
    return [round(b / window, 4) for b in busy]


def _wait_bounds(captured, commands, ranges):
    return [(round(c["start"] - captured[last]["t"], 6), round(c["start"] - captured[first]["t"], 6))
            for c, (first, last) in zip(commands, ranges)]


START_PATH = "/rig/trace-start/"


def anchored_capture(packets, sc):
    """A nonce seen in both FIFO streams separates queued pre-capture
    traffic from the measured commands. SC lists its handlers separately
    from its packet receipts, so a tied handler time cannot be ordered."""
    wire = [(i, p) for i, p in enumerate(packets) if p["kind"] == "rig" and
            re.fullmatch(START_PATH + r"[0-9a-f]{32}", p["path"] or "")]
    if len(wire) != 1:
        return None
    i, marker = wire[0]
    heard = [(j, msg) for j, msg in enumerate(sc["messages"]) if msg["name"] == marker["path"]]
    if len(heard) != 1:
        return None
    j, receipt = heard[0]
    if any(row["read"] == receipt["read"] for row in sc["commands"]):
        return None
    return packets[i + 1:], dict(sc, commands=[c for c in sc["commands"] if c["read"] > receipt["read"]],
                                 messages=sc["messages"][j + 1:])


def socket_waits(packets, commands, messages=(), capture_dropped=None):
    """Wire-to-handler waits, unknown outside a jointly observed FIFO span."""
    bounded = anchored_capture(packets, {"commands": commands, "messages": messages})
    if bounded is None or capture_dropped != 0 or len(commands) >= TRACE_ROWS:
        return [None] * len(commands)
    packets, sc = bounded
    prefix = [None] * (len(commands) - len(sc["commands"]))
    commands = sc["commands"]
    captured = [p for p in packets if p["kind"] == "command"]
    end = max((p["t"] for p in packets), default=0)
    required, _ = _capture_matches(captured, commands, end)
    if required is None:
        return prefix + [None] * len(commands)
    exact = [low if low == high else None for low, high in _wait_bounds(captured, commands, required)]
    return prefix + exact + [None] * (len(commands) - len(exact))


def analyze(packets, sc, rxq, began, tcpdump=""):
    """The trace's figures: datagrams into sclang's socket by kind and per
    window, those sclang never handled (by name and first argument), the
    socket's fullest queue and its drops, sclang's handler times by name
    and busy time per window, the waits in the socket."""
    saturated = {"command": len(sc["commands"]) >= TRACE_ROWS, "reply": len(sc["messages"]) >= TRACE_ROWS}
    found = re.search(r"(\d+) packets? dropped by kernel", tcpdump)
    capture_dropped = int(found.group(1)) if found else None
    bounded = anchored_capture(packets, sc)
    if bounded is not None:
        packets, sc = bounded
    into = [p for p in packets if p["kind"] in ("command", "reply", "rig", "other")]
    start = min([p["t"] for p in into] or [began])
    end = max([p["t"] for p in into] or [began]) + WINDOW_S
    # what sclang read before the capture's first datagram is no part of it
    if bounded is None:
        sc = dict(sc, commands=[c for c in sc["commands"] if c["read"] >= start],
                  messages=[m for m in sc["messages"] if m["read"] >= start])
    out = {"captured": {}, "per_window_max": {}, "per_window_mean": {}}
    for kind in ("command", "reply", "rig", "other", "to_server", "to_matron"):
        times = [p["t"] for p in packets if p["kind"] == kind]
        out["captured"][kind] = len(times)
        if kind in ("command", "reply") and times:
            windows = per_window(times, start, end)
            out["per_window_max"][kind] = max(windows)
            out["per_window_mean"][kind] = round(sum(windows) / float(len(windows)), 2)
    out["per_window_max"]["into_sclang"] = max(per_window([p["t"] for p in into], start, end))
    replies = {}
    for p in packets:
        if p["kind"] == "reply":
            replies[p["path"]] = replies.get(p["path"], 0) + 1
    out["replies_by_path"] = replies
    handled = {"command": sc["commands"], "reply": [m for m in sc["messages"]
               if not str(m["name"]).startswith(("/command/", "/rig/"))]}
    out["not_handled"] = {}
    waits = []
    capture_end = max((p["t"] for p in packets), default=began)
    for kind, rows in handled.items():
        captured = [p for p in packets if p["kind"] == kind]
        incomplete = None
        if bounded is None:
            incomplete = "no unambiguous common start marker"
        elif capture_dropped != 0:
            incomplete = "tcpdump drop count unread" if capture_dropped is None else "tcpdump reported packet loss"
        elif saturated[kind]:
            incomplete = "sclang trace reached its row limit"
        if incomplete:
            out["not_handled"][kind] = {"count": None, "by_key": {}, "at_s": [], "ambiguous_count": None,
                                        "error": incomplete}
            continue
        required, optional = _capture_matches(captured, rows, capture_end)
        if required is None:
            out["not_handled"][kind] = {"count": None, "by_key": {}, "at_s": [], "ambiguous_count": None,
                                        "error": "captured arrivals and SC reads cannot be aligned"}
            continue
        keys = [p["key"] for p in captured]
        counts = Counter(keys) - Counter(c["key"] for c in rows[:len(required)])
        certain = _certain_losses(keys, required + optional)
        count = sum(counts.values())
        result = {"count": count, "by_key": {"%s %s" % k: v for k, v in counts.items()},
                  "at_s": [round(captured[i]["t"] - start, 4) for i in certain[:400]],
                  "ambiguous_count": count - len(certain)}
        if optional:
            result.update(count=None, count_bounds=[count - len(optional), count], ambiguous_count=None,
                          by_key_bounds={})
            for key, possible in Counter(keys[first] for first, _ in optional).items():
                name = "%s %s" % key
                maximum = result["by_key"].pop(name)
                result["by_key_bounds"][name] = [maximum - possible, maximum]
        out["not_handled"][kind] = result
        if kind == "command":
            waits = _wait_bounds(captured, rows, required)
    out["rxq_max_bytes"] = max([r[1] for r in rxq] or [0])
    out["rxq_drops"] = (rxq[-1][2] - rxq[0][2]) if rxq else None
    out["rxq_drops_at_s"] = [round(r[0] - start, 4) for r in rxq if r[2] != rxq[0][2]][:50]
    out["handlers"] = handler_stats(sc["commands"])
    busy = busy_by_window(sc["commands"], start, end)
    out["busy_max"] = max(busy) if busy else 0
    out["busy_windows_over_half"] = sum(1 for b in busy if b > 0.5)
    # The earliest and latest alignments are both attainable for the whole
    # stream, so their ordered statistics bound all intermediate alignments.
    lows = sorted(low for low, high in waits)
    highs = sorted(high for low, high in waits)
    for stat, i in (("max", -1), ("p95", int(len(waits) * 0.95))):
        out["wait_" + stat + "_bounds_s"] = [lows[i], highs[i]] if waits else None
        out["wait_" + stat + "_s"] = lows[i] if waits and lows[i] == highs[i] else None
    reads = sorted(m["read"] for m in sc["messages"])
    gaps = [b - a for a, b in zip(reads, reads[1:])]
    out["read_gap_max_s"] = round(max(gaps), 4) if gaps else None
    out["capture_dropped"] = capture_dropped
    out["start"], out["span_s"] = start, round(end - start, 3)
    return out


def node_fates(packets, sc):
    """Each node sclang created (/s_new to the server, in a bundle or
    alone): its def and named controls, when it was created, whether the
    server's /n_go for it reached the socket and whether sclang handled it,
    how long after its creation sclang freed it (/n_free; None if never),
    and whether its /n_end reached the socket and was handled."""
    handled = {}
    for message in sc["messages"]:
        handled.setdefault(message["key"], 0)
        handled[message["key"]] += 1
    fates = {}
    for packet in packets:
        if packet["kind"] == "to_server":
            messages = packet["args"] if packet["path"] == "#bundle" else [(packet["path"], packet["args"])]
            for path, args in messages:
                if path == "/s_new" and len(args) > 1:
                    controls = {args[i]: args[i + 1] for i in range(4, len(args) - 1, 2) if isinstance(args[i], str)}
                    fates[args[1]] = {"def": args[0], "controls": controls, "created": packet["t"], "n_go": False,
                                      "n_go_handled": False, "freed_by_sclang_after_s": None, "n_end": False,
                                      "n_end_handled": False}
                elif path == "/n_free":
                    for node in args:
                        if node in fates and fates[node]["freed_by_sclang_after_s"] is None:
                            fates[node]["freed_by_sclang_after_s"] = round(packet["t"] - fates[node]["created"], 6)
        elif packet["kind"] == "reply" and packet["path"] in ("/n_go", "/n_end") and packet["args"]:
            fate = fates.get(packet["args"][0])
            if fate is not None:
                what = packet["path"][1:]
                fate[what] = True
                count = handled.get((packet["path"], packet["args"][0]), 0)
                if count:
                    fate[what + "_handled"] = True
                    handled[(packet["path"], packet["args"][0])] = count - 1
    return fates


def killed_after_lost_start(fates):
    """The nodes the server started (its /n_go on the wire) whose /n_go
    sclang never handled and which sclang then freed itself: a running
    synth the engine judged a failed start."""
    return sorted(node for node, fate in fates.items() if fate["n_go"] and not fate["n_go_handled"]
                  and fate["freed_by_sclang_after_s"] is not None)


def parse_state(reply):
    """SC_STATE's lines: {voice: {field: text}}."""
    out = {}
    for line in reply.splitlines():
        if line.startswith("rig-state "):
            parts = line.split()
            out[int(parts[1])] = dict(part.split("=", 1) for part in parts[2:] if "=" in part)
    return out


# ------------------------------------------------------------ on the device
# sclang's side: every engine command's OSCdef wrapped to note, after its
# handler, [name, first argument, read from the socket, handler start,
# handler end]; an OSC receive function notes every message's [path, first
# argument, read, entry] (the server's replies among them). Kept in
# preallocated DoubleArrays (no allocation per message but a path's first
# sight), dumped to a file after the event (SC_DUMP), all taken out by
# SC_TRACE_OFF; K lines pair Main.elapsedTime with the wall clock
TRACE_ROWS = 60000
SC_TRACE_ON = (
    # an older rig's entry (a bare function) cannot say which OSCdef it came from: refused, so no
    # wrapper is ever wrapped again (#1797 review)
    '((~rigTraceWrapped ? ()).values.any({ arg v; v.isArray.not })).if({ '
    'postln("rig-trace refused: an older trace") }, { '
    '~rigTraceC = DoubleArray.newClear(%(rows)d * 5); ~rigTraceCn = 0; '
    '~rigTraceM = DoubleArray.newClear(%(rows)d * 4); ~rigTraceMn = 0; '
    '~rigTraceNames = List.new(256); ~rigTraceIx = IdentityDictionary.new; '
    '~rigTraceIndex = { arg sym; var i = ~rigTraceIx[sym]; if (i.isNil) { i = ~rigTraceNames.size; '
    '~rigTraceNames.add(sym); ~rigTraceIx[sym] = i }; i }; '
    '~rigTraceK = List.new(8); ~rigTraceK.add([Main.elapsedTime, Date.localtime.rawSeconds]); '
    '~rigTraceWrapped = ~rigTraceWrapped ?? { IdentityDictionary.new }; '
    # a killed run's entry whose OSCdef a script load freed and made again is
    # dropped, never written back (#1797); one still on its OSCdef stays wrapped
    '~rigTraceWrapped.keys.do({ arg key; var pair = ~rigTraceWrapped[key]; '
    'if (pair.isArray.not or: { pair[0] !== OSCdef.all[key] }) { ~rigTraceWrapped.removeAt(key) } }); '
    'OSCdef.all.keysValuesDo({ arg key, def; var f, ix; '
    'if (def.path.asString.beginsWith("/command/") and: { ~rigTraceWrapped[key].isNil }) { '
    'f = def.func; ix = ~rigTraceIndex.(def.path.asSymbol); ~rigTraceWrapped[key] = [def, f]; '
    'def.prFunc_({ arg msg, time, addr, port; var s = Main.elapsedTime, n, a = msg[1]; '
    'f.value(msg, time, addr, port); n = ~rigTraceCn; '
    'if (n.notNil and: { n + 5 <= ~rigTraceC.size }) { ~rigTraceC[n] = ix; '
    '~rigTraceC[n + 1] = if (a.isNumber) { a } { -1 }; ~rigTraceC[n + 2] = time; ~rigTraceC[n + 3] = s; '
    '~rigTraceC[n + 4] = Main.elapsedTime; ~rigTraceCn = n + 5 } }) } }); '
    '~rigTraceRecv = ~rigTraceRecv ?? { { arg msg, time, addr, port; var n = ~rigTraceMn, a = msg[1]; '
    'if (n.notNil and: { n + 4 <= ~rigTraceM.size }) { ~rigTraceM[n] = ~rigTraceIndex.(msg[0].asSymbol); '
    '~rigTraceM[n + 1] = if (a.isNumber) { a } { -1 }; ~rigTraceM[n + 2] = time; '
    '~rigTraceM[n + 3] = Main.elapsedTime; ~rigTraceMn = n + 4 } } }; '
    'thisProcess.removeOSCRecvFunc(~rigTraceRecv); thisProcess.addOSCRecvFunc(~rigTraceRecv); '
    'postln("rig-trace on " ++ ~rigTraceWrapped.size) })') % {"rows": TRACE_ROWS}
TRACE_REFUSED = ("the trace refused: an older rig's trace left its originals in sclang's ~rigTraceWrapped with "
                 "no record of their OSCdefs, so wrapping again could wrap its wrapper. Load Strata again (a script "
                 "load replaces every command OSCdef, wrapped or not), then in sclang's REPL ~rigTraceWrapped = nil; "
                 "or restart norns (device.sh restart)")
SC_ZERO = ('~rigTraceCn = 0; ~rigTraceMn = 0; ~rigTraceK = List.new(8); '
           '~rigTraceK.add([Main.elapsedTime, Date.localtime.rawSeconds]); postln("rig-trace zero")')
SC_DUMP = (
    '~rigTraceK.add([Main.elapsedTime, Date.localtime.rawSeconds]); File.use("%s", "w", { arg f; var i; '
    '~rigTraceK.do({ arg k; f.write("K " ++ k[0].asStringPrec(17) ++ " " ++ k[1].asStringPrec(17) ++ "\\n") }); '
    '~rigTraceNames.do({ arg n, j; f.write("N " ++ j ++ " " ++ n ++ "\\n") }); '
    'i = 0; while { i < ~rigTraceCn } { f.write("C " ++ ~rigTraceC[i].asInteger ++ " " ++ ~rigTraceC[i + 1].asInteger '
    '++ " " ++ ~rigTraceC[i + 2].asStringPrec(17) ++ " " ++ ~rigTraceC[i + 3].asStringPrec(17) ++ " " '
    '++ ~rigTraceC[i + 4].asStringPrec(17) ++ "\\n"); i = i + 5 }; '
    'i = 0; while { i < ~rigTraceMn } { f.write("M " ++ ~rigTraceM[i].asInteger ++ " " ++ ~rigTraceM[i + 1].asInteger '
    '++ " " ++ ~rigTraceM[i + 2].asStringPrec(17) ++ " " ++ ~rigTraceM[i + 3].asStringPrec(17) ++ "\\n"); '
    'i = i + 4 } }); postln("rig-trace dumped")')
SC_TRACE_OFF = (
    # each function back only on the OSCdef it was taken from (#1797)
    '(~rigTraceWrapped ? ()).keysValuesDo({ arg key, pair; '
    'if (pair.isArray and: { OSCdef.all[key] === pair[0] }) { pair[0].prFunc_(pair[1]) } }); '
    # an older rig's entries stay for the by-hand fix (TRACE_REFUSED)
    '~rigTraceWrapped !? { ~rigTraceWrapped.keys.do({ arg key; if (~rigTraceWrapped[key].isArray) { '
    '~rigTraceWrapped.removeAt(key) } }); if (~rigTraceWrapped.isEmpty) { ~rigTraceWrapped = nil } }; '
    'thisProcess.removeOSCRecvFunc(~rigTraceRecv); ~rigTraceRecv = nil; '
    '~rigTraceC = nil; ~rigTraceM = nil; ~rigTraceCn = nil; ~rigTraceMn = nil; ~rigTraceNames = nil; '
    '~rigTraceIx = nil; ~rigTraceIndex = nil; ~rigTraceK = nil; postln("rig-trace off")')
# the engine's own record of each voice after an event (#1420): source,
# whether it runs, its voice, grain and mod synths (node id, p playing or x
# not), its releasing, fading and cutting synths, its unconfirmed starts and
# the ring readers it owns
SC_STATE = (
    'var e = Crone.engine, ids = { arg list; list.collect({ arg s; s.nodeID }).asArray.sort }; '
    '(0..6).do({ arg v; var keys = [e.voiceKey(v), e.grainKey(v), e.modKey(v)]; '
    'postln("rig-state " ++ (v + 1) ++ " source=" ++ e.grainSource[v] ++ " running=" ++ e.voiceRunning(v).binaryValue '
    '++ " synths=" ++ keys.collect({ arg k; var s = e.synths[k]; '
    'if (s.isNil) { "-" } { s.nodeID.asString ++ (if (s.isPlaying) { "p" } { "x" }) } }).join(",") '
    '++ " releasing=" ++ ids.(e.releasingSynths[v].values).join(",") ++ " fading=" ++ ids.(e.fadingSynths[v]).join(",") '
    '++ " cutting=" ++ ids.(e.cuttingSynths[v]).join(",") ++ " unconfirmed=" '
    '++ ids.(e.unconfirmedStarts.keys.select({ arg s; keys.any({ arg k; e.synths[k] === s }) '
    'or: { e.fadingSynths[v].includes(s) } or: { e.cuttingSynths[v].includes(s) } })).join(",") '
    '++ " readers=" ++ ids.(e.ringReaders.keys.select({ arg s; e.ringReaders[s] == v })).join(",") '
    '++ " buses=" ++ [e.granBuses[v].index, e.voicePathBus(v, 0).index, e.voicePathBus(v, 1).index].join(",")) }); '
    'postln("rig-state-end")')
SC_TREE = ('OSCFunc({ arg msg; postln("rig-tree " ++ msg.join(" ")) }, \'/g_queryTree.reply\').oneShot; '
           'Crone.server.sendMsg(\'/g_queryTree\', 0, 0)')
SAMPLER = "rxq_sampler.py"
EVENT_SECONDS = {"cuts": 14, "switches": 16, "at_once": 9, "proof": 6}
SETTLE_S = 8


def capture_start(rig, tag, seconds):
    """tcpdump on the loopback for every datagram to or from sclang's port,
    and the socket sampler (with sclang's and scsynth's threads), for
    `seconds`, in the background on the device: the ssh process and the
    files' names on the device."""
    import subprocess
    names = {kind: "%s/trace-%s.%s" % (norns.RIG_AUDIO, tag, kind) for kind in ("pcap", "rxq", "tcpdump")}
    names["threads"] = names["rxq"] + ".threads"
    pids = ",".join(rig.device.ssh("pgrep -x sclang; pgrep -x scsynth").split())
    command = ("sudo timeout %d tcpdump -i lo -n -s 0 -B 65536 -U -Z %s -w %s 'udp port %d' 2>%s & "
               "timeout %d python3 %s/%s %d %s %X %s & wait" % (
                   seconds, norns.user(), names["pcap"], SCLANG_PORT, names["tcpdump"], seconds + 2, norns.RIG_AUDIO,
                   SAMPLER, seconds, names["rxq"], SCLANG_PORT, pids))
    process = subprocess.Popen(["ssh", "-n", "-o", "BatchMode=yes", rig.device.target, command],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(2.5)
    return process, names


def capture_finish(rig, process, names, tag):
    """The capture waited out, its files fetched into the section's folder
    (an earlier run's file of a name kept) and removed from the device by name."""
    process.wait(timeout=180)
    local = {}
    for kind, remote in names.items():
        path = rig.evidence_path(SECTION, "trace-%s.%s" % (tag, "pcap" if kind == "pcap" else kind + ".txt"))
        rig.device.fetch(remote, path)
        rig.device.ssh("rm -f -- %s" % remote)
        local[kind] = path
    return local


def sc_dump(rig, tag):
    """sclang's trace dumped on the device, fetched, removed by name."""
    remote = "%s/%s/trace-%s-sc.txt" % (norns.home(), norns.RIG_AUDIO, tag)
    rig.device.sc(SC_DUMP % remote, wait=90, until="rig-trace dumped")
    path = rig.evidence_path(SECTION, "trace-%s-sc.txt" % tag)
    rig.device.fetch(remote, path)
    rig.device.ssh("rm -f -- %s/trace-%s-sc.txt" % (norns.RIG_AUDIO, tag))
    return path


def run_event(rig, event):
    """One event (EVENT_SECONDS' names): cuts' load, 7.3's 70 switches, all
    seven voices' sources at once (section1391's), or the proof's burst of
    3000 setMasterDrift (unpaced, it overflows the socket on purpose)."""
    import late
    import section1391
    import section17
    if event == "cuts":
        return section17.load_set(rig, "cuts")
    late.quiet_strata(rig)
    if event == "switches":
        return section17.switches(rig)
    if event == "at_once":
        return section1391.all_at_once(rig)
    if event == "proof":
        return section1391.burst(rig, 3000)
    raise norns.RigError("no event %s (events: %s)" % (event, ", ".join(EVENT_SECONDS)))


def summarize(files, began):
    """analyze over the files capture_finish and sc_dump wrote."""
    with open(files["rxq"], encoding="utf-8") as handle:
        rxq = parse_rxq(handle.read())
    with open(files["sc"], encoding="utf-8") as handle:
        sc = parse_sc_trace(handle.read())
    with open(files["tcpdump"], encoding="utf-8", errors="replace") as handle:
        tcpdump = handle.read()
    return analyze(classify(read_pcap(files["pcap"])), sc, rxq, began, tcpdump)


def summary_text(record):
    s = record["summary"]
    wait = s["wait_max_s"]
    if wait is None and s.get("wait_max_bounds_s"):
        wait = "%s to %s" % tuple(s["wait_max_bounds_s"])

    def loss_text(kind):
        loss = s["not_handled"][kind]
        if "count_bounds" in loss:
            return "%s to %s" % tuple(loss["count_bounds"])
        return loss["count"] if loss["count"] is not None else "unverified (%s)" % loss.get("error", "unread")

    return ("%d commands and %d replies into sclang; not handled: %s commands, %s replies; DF20 +%s; socket at most "
            "%d bytes; handlers busy at most %.0f%% of a window; longest in-capture wait %s s; longest gap between reads %s s; "
            "%d repairs; mismatches %s" % (
                s["captured"].get("command", 0), s["captured"].get("reply", 0), loss_text("command"),
                loss_text("reply"), record["df20_rise"], s["rxq_max_bytes"], 100 * s["busy_max"],
                wait, s["read_gap_max_s"], record["repairs"],
                [(m["voice"], m["field"]) for m in record["mismatches"]]))


def traced_event(rig, event, window, checks, refill=None):
    """One event traced at the gate's burst and refill, its checks on or off: the
    capture, the sampler and sclang's trace, then (once the gate drained
    and the capture's SETTLE_S ran out) the engine's state, the node tree
    and both sides' voices. The files are kept; the record is returned."""
    import section1391
    import section17
    settings = section1391.gate_settings(rig, window=window, refill=refill, checks=checks)
    tag = "%s-w%d-r%d-%s-%s" % (event, settings["window"], settings["refill"],
                                "checks" if settings["checks"] else "nochecks", time.strftime("%H%M%S"))
    rig.device.sc(SC_ZERO, wait=3, until="rig-trace zero")
    df20, repairs = section17.drops(rig).get("DF20"), section1391.repairs(rig)
    process, names = capture_start(rig, tag, EVENT_SECONDS[event] + SETTLE_S)
    marker = START_PATH + uuid.uuid4().hex
    rig.device.lua('osc.send_crone("%s"); print("rig-trace marker sent")' % marker,
                   wait=2, until="rig-trace marker sent")
    began = time.time()
    run_event(rig, event)
    section1391.wait_drained(rig)
    files = capture_finish(rig, process, names, tag)
    files["sc"] = sc_dump(rig, tag)
    state = rig.device.sc(SC_STATE, wait=5, until="rig-state-end")
    tree = rig.device.sc(SC_TREE, wait=5, until="rig-tree")
    reads = section1391.read_voices(rig)
    record = {"event": event, "settings": settings, "window": settings["window"], "checks": settings["checks"],
              "tag": tag, "began": began,
              "df20_rise": section17.drops(rig).get("DF20") - df20, "repairs": section1391.repairs(rig) - repairs,
              "state": parse_state(state), "tree": [line for line in tree.splitlines() if line.startswith("rig-tree")],
              "mismatches": section1391.voice_mismatches(reads), "reads": [list(r) for r in reads],
              "files": {kind: os.path.relpath(path, rig.out) for kind, path in files.items()}}
    record["summary"] = summarize(files, began)
    rig.log("#1391 trace %s: %s" % (tag, summary_text(record)))
    return record


def with_trace(rig, body):
    """body(the gate's settings found) with sclang's trace on and the
    sampler on the device; the gate's settings put back as found, the
    trace taken out and the sampler removed by name, whatever happens."""
    import section1391
    found = section1391.gate_settings(rig)
    rig.device.send(os.path.join(os.path.dirname(os.path.abspath(__file__)), SAMPLER),
                    "%s/%s" % (norns.RIG_AUDIO, SAMPLER))
    refused = False
    try:
        reply = rig.device.sc(SC_TRACE_ON, wait=5, until="rig-trace ")
        if any(line.startswith("rig-trace refused") for line in (reply or "").splitlines()):
            refused = True
            raise norns.RigError(TRACE_REFUSED)
        return body(found)
    finally:
        try:
            section1391.restore_gate_settings(rig, found)
        finally:
            try:
                if not refused:  # a refusal installed nothing, and the older entries stay for the fix
                    norns.sc_confirmed(rig.device, SC_TRACE_OFF, "rig-trace off",
                                       "the trace's removal (trace1391.SC_TRACE_OFF)")
            finally:
                rig.device.ssh("rm -f -- %s/%s" % (norns.RIG_AUDIO, SAMPLER))


def socket_trace(rig, events="cuts,switches,at_once", windows="100", checks="off", refills=None):
    """Trace the events at every burst and refill combination, with the
    checks off or on. With no refill list, keep the running refill.
    The trace files and socket-trace.json live in 1391/."""
    import section1391
    if "cuts" in events.split(","):
        norns.require_window(rig, "socket_trace")
    out = {"traces": []}

    def body(found):
        out["settings_found"] = found
        for window, refill in section1391.gate_trials(windows, refills, found["refill"]):
            for event in [e for e in events.split(",") if e]:
                out["traces"].append(traced_event(rig, event, window, checks == "on", refill))
                rig.report("rig.stop_all(); rig.status()", "status")
                time.sleep(2)
        return out
    rig.listen(SECTION)
    try:
        with_trace(rig, body)
    finally:
        rig.quiet()
        rig.save_json(SECTION, "socket-trace", out)
    return 0
