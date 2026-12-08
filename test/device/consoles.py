#!/usr/bin/env python3
"""The device rig's consoles: what matron and sclang print, captured for a
whole run, and scanned for the lines a player watching maiden would call a
fault; and a soak's samples summarized (Python's standard library only).

    python3 test/device/consoles.py scan <console.txt> ...

A norns serves matron's REPL (port 5555) and sclang's (5556) through
nng's bus protocol. Listener keeps one connection open, assembles output
lines across WebSocket messages and writes each line to a file
with its time. See docs/notes/test-harness/device-rig.md.
"""
import os
import re
import socket
import sys
import threading
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "tools", "factory"))
import repl  # noqa: E402  (tools/factory/repl.py: the handshake and frames)

# The faults, first match wins (a clock's resume error is also a Lua error)
FAULTS = [
    ("alloc failed", re.compile(r"alloc failed", re.I)),
    ("grey count", re.compile(r"grey count", re.I)),
    ("clock resume", re.compile(r"bad argument #1 to 'resume'")),
    ("no synced", re.compile(r"no \S+ from the server within")),
    ("server failure", re.compile(r"FAILURE IN SERVER")),
    ("sclang error", re.compile(r"^\s*(ERROR|ERROR:|\*\*\* ERROR)|^ERROR:")),
    ("give up", re.compile(r"abandoned|giving up|gave up", re.I)),
    ("cannot", re.compile(r"^strata: cannot ")),
    ("lua error", re.compile(r"\.lua:\d+: |stack traceback|attempt to (index|call|perform|compare|concatenate)")),
    ("crash", re.compile(r"Segmentation fault|core dumped|Aborted|terminate called", re.I)),
    ("late", re.compile(r"^late \d")),
]


STAMP = re.compile(r"^\d+\.\d+ ")

# The filed findings a console line shows again (the issue, the line's text)
RECURRENCES = [
    ("#1385", re.compile(r"not loaded: the scenes in no PSET could not be kept")),
]


def recurrences(lines):
    """[(issue, line)] for each line that shows a filed finding again."""
    found = []
    for line in lines:
        line = STAMP.sub("", line, count=1)
        for issue, pattern in RECURRENCES:
            if pattern.search(line):
                found.append((issue, line))
                break
    return found


def scan(lines):
    """[(kind, line)] for each line that names a fault (a Listener file's
    time before a line is set aside)."""
    found = []
    for line in lines:
        line = STAMP.sub("", line, count=1)
        for kind, pattern in FAULTS:
            if pattern.search(line):
                found.append((kind, line))
                break
    return found


def window_coverage(lines, start, end, host, port):
    """Did one live connection to this REPL span the entire action?"""
    if start is None or end < start:
        return "window bounds missing or out of order"
    listening = "rig-console: listening to %s:%d" % (host, port)
    connected = False
    for line in lines:
        stamp, _, body = line.partition(" ")
        if not body.startswith("rig-console:"):
            continue
        try:
            when = float(stamp)
        except ValueError:
            return "untimed listener event"
        if when > end:
            # A matching WebSocket pong fences the data queued before quiet().
            if body == "rig-console: drained":
                return "observed" if connected else "disconnected at end"
            # A disconnect noticed while stopping may already have lost
            # output sent during the action. Do not count it as clean.
            return "connection changed before the listener stopped"
        connected = body == listening
        if when >= start:
            return "connection changed during the window"
    return "listener end unobserved"


def summarize(samples):
    """A soak's samples (dicts with t, jack_cpu, xruns (read since the last
    sample), temp, matron_rss_kb, scsynth_rss_kb, sclang_rss_kb, df20,
    df16) as one summary."""
    def values(key):
        return [s[key] for s in samples if s.get(key) is not None]

    def rise(key):
        got = values(key)
        return got[-1] - got[0] if got else None

    cpu = values("jack_cpu")
    summary = {
        "samples": len(samples),
        "minutes": round((samples[-1]["t"] - samples[0]["t"]) / 60, 1) if samples else 0,
        "jack_cpu_max": max(cpu) if cpu else None,
        "jack_cpu_mean": round(sum(cpu) / len(cpu), 1) if cpu else None,
        "xruns_total": sum(values("xruns")),
        "temp_max": max(values("temp")) if values("temp") else None,
        "df20_rise": rise("df20"),
        "df16_rise": rise("df16"),
    }
    for process in ("matron", "scsynth", "sclang"):
        summary[process + "_rss_growth_kb"] = rise(process + "_rss_kb")
        got = values(process + "_rss_kb")
        summary[process + "_rss_max_kb"] = max(got) if got else None
    summary["matron_lua_growth_kb"] = rise("matron_lua_kb")
    return summary


# The recorder's own xruns, measured (sections.recorder_cost): 0 at a 300 s
# recording's start, middle and stop with Strata silent and with seven voices
# playing (xruns/recorder-cost*.json), so every xrun inside a recording is
# Strata's; phase 1's edge xruns (xrun-probe-phases.json) did not reproduce
RECORDER_EDGE_S = 0.0


def xrun_reads(samples):
    """The soak samples whose xrun counter was read: an integer `xruns` at
    a numeric time, from a sample with no error (Rig.sample keeps a sample
    whose in-band read failed, with `audio_error` and no `xruns`, #1799)."""
    return [s for s in samples if isinstance(s, dict) and "error" not in s
            and type(s.get("xruns")) is int and type(s.get("t")) in (int, float)]


def attribute_xruns(samples, windows, edge_s=RECORDER_EDGE_S):
    """Each read's xruns (counted since the read before it) as the rig's
    when that interval meets the first `edge_s` after a recording's start
    or stop (`windows`: (start, stop); jack_rec joining or leaving JACK's
    graph makes xruns), else Strata's, a recording's steady middle among
    them. The first read's count is from before the run, and not counted:
    a soak's read before its loop (`xruns_before_soak`, sections.soak),
    so the loop's first read counts the soak's first interval (#2051), else
    the first read; `reads` says how many reads there were (fewer than two
    count nothing). `failed_reads`: every in-band read that failed
    (audio_error and no xruns, or a `xruns_before_soak` not read; #2032):
    rig.audio() clears the counter, so each lost the count since the read
    before it."""
    out = {"rig": 0, "strata": 0, "strata_reads": []}
    kept = [s for s in samples if isinstance(s, dict) and "error" not in s]
    opening = kept[0] if kept and "xruns_before_soak" in kept[0] else None
    reads = xrun_reads(samples)
    if (opening is not None and type(opening["xruns_before_soak"]) is int
            and type(opening.get("t")) in (int, float)):
        reads = [dict(opening, xruns=opening["xruns_before_soak"])] + [r for r in reads if r is not opening]
    out["reads"] = len(reads)
    out["failed_reads"] = sum(1 for s in kept if (type(s["xruns_before_soak"]) is not int if "xruns_before_soak" in s
                                                  else "audio_error" in s and type(s.get("xruns")) is not int))
    if reads and reads[0]["xruns"]:
        out["uncounted_first"] = reads[0]["xruns"]
    for previous, read in zip(reads, reads[1:]):
        if not read["xruns"]:
            continue
        edges = [edge for start, stop in windows for edge in (start, stop)]
        if edge_s > 0 and any(edge <= read["t"] and edge + edge_s > previous["t"] for edge in edges):
            out["rig"] += read["xruns"]
        else:
            out["strata"] += read["xruns"]
            out["strata_reads"].append([read["t"], read["xruns"]])
    return out


class FrameReader(repl.Buffered):
    """An idle timeout is safe to retry. A timeout inside a frame is a gap."""

    def read_frame(self):
        self.frame_bytes = 0
        try:
            return repl.read_frame(self)
        except socket.timeout:
            if self.frame_bytes:
                raise ConnectionError("timed out in a partial WebSocket frame")
            raise

    def recv(self, count):
        chunk = super().recv(count)
        self.frame_bytes += len(chunk)
        return chunk


class Listener:
    """One REPL's output, every frame, appended to a file with the time
    (seconds since the epoch) before each line, until stop(). Reconnects
    when the REPL goes away (a restart), writing a line saying so."""

    def __init__(self, host, port, path):
        self.host, self.port, self.path = host, port, path
        self.stopped = threading.Event()
        self.thread = threading.Thread(target=self.run, daemon=True)

    def start(self):
        self.thread.start()
        return self

    def stop(self):
        self.stopped.set()
        if self.thread.ident is not None:
            self.thread.join(timeout=5)
            if self.thread.is_alive():
                raise TimeoutError("console listener still running on port %s" % self.port)

    def write(self, handle, text):
        stamp = "%.9f " % time.time()
        for line in text.splitlines():
            handle.write(stamp + line + "\n")
        handle.flush()

    def run(self):
        with open(self.path, "a", encoding="utf-8") as handle:
            while not self.stopped.is_set():
                try:
                    sock = socket.create_connection((self.host, self.port), timeout=5)
                except OSError as problem:
                    self.write(handle, "rig-console: cannot connect to %s:%d (%s)" % (self.host, self.port, problem))
                    self.stopped.wait(2)
                    continue
                try:
                    reader = FrameReader(sock, repl.handshake(sock, self.host, self.port))
                    self.write(handle, "rig-console: listening to %s:%d" % (self.host, self.port))
                    self.read_until_stopped(sock, reader, handle)
                except (OSError, EOFError, ConnectionError) as problem:
                    self.write(handle, "rig-console: lost %s:%d (%s)" % (self.host, self.port, problem))
                finally:
                    sock.close()
                self.stopped.wait(1)
            self.write(handle, "rig-console: stopped")

    def read_until_stopped(self, sock, reader, handle):
        tail = bytearray()
        previous_cr = False
        try:
            for message in self.messages_until_stopped(sock, reader):
                if not message:
                    continue
                if previous_cr and message.startswith(b"\n"):
                    message = message[1:]
                previous_cr = message.endswith(b"\r")
                for part in message.splitlines(keepends=True):
                    tail.extend(part)
                    if part.endswith((b"\r", b"\n")):
                        self.write(handle, tail.decode("utf-8", "replace"))
                        tail.clear()
        finally:
            if tail:
                self.write(handle, tail.decode("utf-8", "replace"))
        self.write(handle, "rig-console: drained")

    def messages_until_stopped(self, sock, reader):
        message = b""
        fragmented = False
        token = None
        while True:
            if self.stopped.is_set() and token is None:
                # Keep reading through a reply on this same connection so
                # an already queued fault cannot be discarded by stop().
                token = os.urandom(16)
                deadline = time.monotonic() + 2.0
                repl.send_frame(sock, repl.OPCODE_PING, token)
            timeout = 1.0 if token is None else deadline - time.monotonic()
            if timeout <= 0:
                raise ConnectionError("no final WebSocket pong")
            reader.settimeout(min(1.0, timeout))
            try:
                final, opcode, payload = reader.read_frame()
            except socket.timeout:
                continue
            if opcode == repl.OPCODE_CLOSE:
                raise ConnectionError("peer closed")
            if opcode == repl.OPCODE_PING:
                repl.send_frame(sock, repl.OPCODE_PONG, payload)
            elif opcode == repl.OPCODE_PONG:
                if payload == token:
                    if fragmented:
                        raise ConnectionError("final pong during a fragmented message")
                    return
            else:
                message += payload
                fragmented = not final
                if final:
                    yield message
                    message = b""


def main():
    if len(sys.argv) < 3 or sys.argv[1] != "scan":
        print("usage: consoles.py scan <console.txt> ...", file=sys.stderr)
        return 2
    total = 0
    for path in sys.argv[2:]:
        with open(path, encoding="utf-8", errors="replace") as handle:
            for kind, line in scan(handle.read().splitlines()):
                print("%s: %s: %s" % (path, kind, line))
                total += 1
    return 1 if total else 0


if __name__ == "__main__":
    sys.exit(main())
