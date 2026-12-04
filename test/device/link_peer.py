"""Drive the unmodified Ableton LinkHut JACK example shipped at norns' Link pin."""
import argparse
import contextlib
import hashlib
import json
import os
import pty
import re
import subprocess
import threading
import time
from pathlib import Path

import wavmeasure


ROW = re.compile(r"(yes|no)\s*\|\s*(\d+)\s*\|\s*(\d+)\s*\|\s*(yes|no)\s+\[(playing|stopped)\]\s*\|\s*"
                 r"(\d+(?:\.\d+)?)\s*\|\s*(-?\d+(?:\.\d+)?)\s*\|\s*[XO]+")
DEADLINE = 12
MAX_REPORT_GAP = .25  # LinkHut prints every 10 ms


def snapshot(line):
    fields = ROW.fullmatch(line.strip())
    if fields:
        enabled, peers, quantum, sync, transport, bpm, beat = fields.groups()
        return dict(enabled=enabled == "yes", peers=int(peers), quantum=int(quantum),
                    sync=sync == "yes", playing=transport == "playing", bpm=float(bpm), beat=float(beat))


class Peer:
    def __init__(self, binary, log):
        self.condition = threading.Condition()
        self.state = None
        self.seq = 0
        self.monitors = []
        self.ended = False
        self.master, slave = pty.openpty()
        try:
            self.process = subprocess.Popen([binary], stdin=slave, stdout=subprocess.PIPE,
                                            stderr=log, env=dict(os.environ, JACK_NO_START_SERVER="1"))
        except BaseException:
            os.close(self.master)
            raise
        finally:
            os.close(slave)
        self.reader = threading.Thread(target=self.read, daemon=True)
        self.reader.start()

    def read(self):
        pending = b""
        try:
            while block := os.read(self.process.stdout.fileno(), 4096):
                *rows, pending = (pending + block).split(b"\r")
                for row in rows:
                    state = snapshot(row.decode(errors="replace").split("\n")[-1])
                    if state:
                        self.observe(state)
        finally:
            with self.condition:
                self.ended = True
                self.condition.notify_all()

    def observe(self, state):
        with self.condition:
            now = time.monotonic()
            self.state = dict(state, host_s=now)
            for expected, stats in self.monitors:
                previous = stats["last_s"] if stats["last_s"] is not None else stats["began_s"]
                stats["max_gap_s"] = max(stats["max_gap_s"], now - previous)
                if stats["first_s"] is None:
                    stats["first_s"] = now
                stats["last_s"] = now
                stats["samples"] += 1
                mismatch = any(state[key] != value for key, value in expected.items())
                rows = stats.get("rows")
                if rows is not None:
                    previous_wrong = bool(rows and any(rows[-1][key] != val for key,val in expected.items()))
                    if not rows or now - rows[-1]["host_s"] >= .05 or previous_wrong != mismatch:
                        if len(rows) >= 4096:
                            stats["overflow"] = True
                        else:
                            rows.append(dict(self.state))
                if mismatch:
                    stats["mismatches"] += 1
                    if stats["first_mismatch"] is None:
                        stats["first_mismatch"] = self.state.copy()
            self.seq += 1
            self.condition.notify_all()

    def wait(self, **want):
        with self.condition:
            seq = self.seq
            fresh = self.condition.wait_for(lambda: self.ended or self.seq > seq and
                                            all(self.state[k] == v for k, v in want.items()), DEADLINE)
            if not fresh or self.ended:
                raise RuntimeError("LinkHut did not report %s, last state %s" % (want, self.state))
            return self.state.copy()

    @contextlib.contextmanager
    def monitor(self, *, capture_rows=False, **expected):
        with self.condition:
            stats = dict(samples=0, mismatches=0, first_mismatch=None, began_s=time.monotonic(),
                         first_s=None, last_s=None, max_gap_s=0)
            if capture_rows:
                stats["rows"] = []
            self.monitors.append((expected, stats))
        try:
            yield stats
        finally:
            with self.condition:
                self.monitors.remove((expected, stats))
                stats["ended_s"] = time.monotonic()
                previous = stats["last_s"] if stats["last_s"] is not None else stats["began_s"]
                stats["max_gap_s"] = max(stats["max_gap_s"], stats["ended_s"] - previous)
        if self.ended or stats.get("overflow") or stats["samples"] < 2 or stats["mismatches"] or stats["max_gap_s"] > MAX_REPORT_GAP:
            raise RuntimeError("Link peer changed during capture: " + str(stats))

    def key(self, key, **want):
        os.write(self.master, key.encode("ascii"))
        return self.wait(**want)

    def close(self):
        try:
            if self.process.poll() is None:
                os.write(self.master, b"q")
                try:
                    self.process.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    self.process.kill()
                    self.process.wait()
        finally:
            os.close(self.master)
            self.reader.join(timeout=2)
            self.process.stdout.close()


def clicks(channel, rate):
    peak = max(map(abs, channel), default=0)
    if not peak:
        return []
    threshold = peak * .1
    found, last = [], -rate
    for i, value in enumerate(channel):
        if abs(value) >= threshold:
            if i - last > rate // 10:
                found.append(i)
            last = i
    return found


def reference(channel, rate, bpm, quantum):
    """Read LinkHut's 1568 Hz downbeat and 1109 Hz quarter-note tones from the WAV."""
    hits = clicks(channel, rate)
    period = rate * 60 / bpm
    # A clipped first tone can look like a click at frame zero. Include both
    # edges and that possible partial tone when looking for a missing beat.
    boundaries = [0, *hits, len(channel)]
    if any(b - a > period + rate * .02 for a, b in zip(boundaries, boundaries[1:])):
        raise ValueError("missing beat in the metronome recording")
    accents, measured = [], []
    for index, frame in enumerate(hits):
        if frame < rate / 10 or frame + rate // 10 >= len(channel):
            continue  # partial click at the edge
        start = frame + rate // 100
        tone = channel[start:start + rate // 25]
        hz = sum(left <= 0 < right for left, right in zip(tone, tone[1:])) * rate / len(tone)
        if abs(hz - 1568) < 60:
            accents.append(index)
        elif abs(hz - 1109) >= 60:
            raise ValueError("unrecognized metronome frequency")
        measured.append(index)
    if not accents or len(measured) < quantum or len(hits) < int(len(channel) / period) - 1:
        raise ValueError("metronome omitted a click or bar accent")
    if any((index - accents[0]) % quantum == 0 and index not in accents
           or (index - accents[0]) % quantum != 0 and index in accents for index in measured):
        raise ValueError("wrong metronome bar accents")
    beats = [hits[i] for i in measured]
    errors = [abs(b-a-period) for a,b in zip(beats, beats[1:])]
    if not errors or max(errors) > rate * .02:
        raise ValueError("metronome period outside 20 milliseconds")
    drift = max(abs(frame - beats[0] - i * period) for i, frame in enumerate(beats))
    if drift > rate * .02:
        raise ValueError("metronome drift exceeded 20 milliseconds")
    return dict(click_frames=hits, accents=accents, max_period_error_frames=round(max(errors), 3),
                max_drift_frames=round(drift, 3))


def compare_clicks(channels, rate, bpm, quantum):
    """Workstation control uses the two clients' distinct JACK output ports."""
    if len(channels) != 2 or len(channels[0]) != len(channels[1]):
        raise ValueError("expected equal-length independent channels")
    hits = [clicks(channel, rate) for channel in channels]
    period = rate * 60 / bpm
    # Exclude partial clicks at either edge. Keep full, nearly aligned endpoints.
    beats = [[x for x in side if period / 3 < x < len(channels[0]) - period / 3] for side in hits]
    expected = (len(channels[0]) - 2 * period / 3) / period
    if len(beats[0]) != len(beats[1]) or len(beats[0]) < max(quantum, int(expected) - 1):
        raise ValueError("missing independent metronome beats")
    differences = [abs(l-r) for l,r in zip(*beats)]
    intervals = [abs(b-a-period) for side in beats for a,b in zip(side, side[1:])]
    if not intervals or max(intervals) > rate * .02 or max(differences) > rate * .01:
        raise ValueError("misaligned or missing metronome clicks")
    return dict(pairs=len(beats[0]), max_between_frames=max(differences),
                max_period_error_frames=round(max(intervals), 3))


def bar_alignment(references, rate, frames, bpm):
    # Discard partial edge clicks in either client before pairing full bar accents.
    margin = rate * 60 / bpm / 3
    bars = [[ref["click_frames"][i] for i in ref["accents"]
             if margin < ref["click_frames"][i] < frames - margin] for ref in references]
    if not bars[0] or len(bars[0]) != len(bars[1]):
        raise ValueError("missing corresponding bar accents")
    difference = max(abs(left-right) for left, right in zip(*bars))
    if difference > rate * .01:
        raise ValueError("metronome bar accents differ by more than 10 milliseconds")
    return difference


def capture(path, ports, seconds):
    subprocess.run(["jack_rec", "-b", "16", "-d", str(seconds), "-f", str(path), *ports],
                   stdout=subprocess.DEVNULL, check=True, timeout=seconds+5)
    rate, channels = wavmeasure.read_wav(str(path))
    if rate != 48000 or len(channels) != len(ports) or any(len(c) != rate * seconds for c in channels):
        raise ValueError("JACK capture has the wrong duration, rate or number of channels")
    return rate, channels


def measure_output(path, ports, seconds, peers, trial, save):
    """Keep endpoint and WAV evidence even if a later clock or audio check fails."""
    bpm = trial["bpm"]
    trial.update(requested_seconds=seconds, ports=ports, monitored=[])
    want = dict(enabled=True, peers=1, bpm=bpm, playing=True, quantum=4)
    save("start")
    try:
        with contextlib.ExitStack() as stack:
            for peer in peers:
                trial["monitored"].append(stack.enter_context(peer.monitor(**want)))
            try:
                rate, channels = capture(path, ports, seconds)
                trial.update(rate=rate, frames=len(channels[0]))
            finally:
                if path.is_file():
                    trial["sha256"] = hashlib.sha256(path.read_bytes()).hexdigest()
                    save("wav")
        trial["after"] = [peer.wait(**want) for peer in peers]
        save("endpoints")
        refs = [reference(channel, rate, bpm, 4) for channel in channels]
        trial["references"] = refs
        if len(channels) == 2:
            trial["audio"] = compare_clicks(channels, rate, bpm, 4)
            trial["max_bar_difference_frames"] = bar_alignment(refs, rate, len(channels[0]), bpm)
    except Exception as error:
        trial["error"] = str(error)
        save("error")
        raise
    save("complete")


def proof(binary, out, seconds):
    from rig import new_evidence

    out.mkdir(exist_ok=False)
    with contextlib.ExitStack() as stack:
        log = stack.enter_context(open(new_evidence(out / "jack.log"), "w"))
        first = Peer(binary, log)
        stack.callback(first.close)
        first.wait(enabled=False, peers=0)
        second = Peer(binary, log)
        stack.callback(second.close)
        second.wait(enabled=False, peers=0)
        ports = subprocess.check_output(["jack_lsp"], text=True).splitlines()
        outputs = [port for port in ports if re.fullmatch(r"LinkHut(?:-\d+)?:out_1", port)]
        if len(outputs) != 2:
            raise RuntimeError("expected only two LinkHut clients on this private JACK server")
        states = stack.enter_context(open(new_evidence(out / "observations.jsonl"), "w", buffering=1))
        def note(label, **fields):
            states.write(json.dumps(dict(event=label, **fields), allow_nan=False) + "\n")
        first.key("s", sync=True)
        second.key("s", sync=True)
        first.key("a", enabled=True, peers=0)
        first.key(" ", playing=True)
        second.wait(playing=False, enabled=False, peers=0)
        time.sleep(2.1)  # allow LinkHut's initial count-in
        rate, audio = capture(new_evidence(out / "detached.wav"), outputs, 3)
        if len(clicks(audio[0], rate)) < 3 or any(audio[1]):
            raise RuntimeError("disconnected negative control failed")
        note("detached", leader=first.wait(peers=0), follower=second.wait(peers=0),
             audible_frames=[sum(bool(v) for v in channel) for channel in audio])
        first.key(" ", playing=False)
        second.key("a", enabled=True, peers=1)
        first.wait(enabled=True, peers=1)
        second.key("r", quantum=3)
        note("quantum-local", leader=first.wait(quantum=4), follower=second.wait(quantum=3))
        second.key("t", quantum=4)
        first.key(" ", playing=True)
        second.wait(playing=True, peers=1)
        for bpm in (90, 120, 160):
            current = int(first.wait()["bpm"])
            for step in range(current, bpm, 1 if current < bpm else -1):
                delta = 1 if step < bpm else -1
                first.key("e" if delta == 1 else "w", bpm=step+delta)
            a, b = first.wait(bpm=bpm, peers=1), second.wait(bpm=bpm, peers=1)
            path = new_evidence(out / ("%d.wav" % bpm))
            trial = dict(bpm=bpm, leader=a, follower=b, path=path.name)
            note("tempo-selected", **trial)
            time.sleep(4 * 60 / bpm)
            measure_output(path, outputs, seconds, [first, second], trial,
                           lambda phase: note("joined-" + phase, **trial))
        first.key(" ", playing=False)
        note("stop", leader=first.wait(playing=False), follower=second.wait(playing=False, peers=1))
        rate, audio = capture(new_evidence(out / "stopped.wav"), outputs, 2)
        if any(any(channel) for channel in audio):
            raise RuntimeError("stopped control has audio")
        second.key("a", enabled=False, peers=0)
        note("left", leader=first.wait(peers=0), follower=second.wait(peers=0))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", help="JACK LinkHut from norns' pinned Ableton checkout")
    parser.add_argument("output", type=Path, help="new evidence directory on a private JACK server/network")
    parser.add_argument("--seconds", type=int, choices=range(8, 121), default=60, metavar="8..120")
    args = parser.parse_args()
    proof(args.binary, args.output, args.seconds)
