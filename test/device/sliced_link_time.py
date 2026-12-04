"""Bound two independent JACK recordings in workstation JACK microseconds (section 12.2)."""

import array
import base64
import bisect
import hashlib
import io
import json
import math
import os
from pathlib import Path
import re
import select
import socket
import shlex
import struct
import subprocess
import sys
import threading
import time
import uuid
import wave
import zlib

from rig import new_evidence
import sliced_presentation as presentation


_PACKET = struct.Struct("<16s6I2Q")
_FRAME_MODULUS = 1 << 32  # jack_nframes_t on the wire
LIMIT_US = 10000
SOURCES = {"host": ["LinkHut:out_1"], "device": ["SuperCollider:out_1", "SuperCollider:out_2"]}
SOURCE = Path(__file__).with_name("sliced_link_stamp.c")


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def identity(capture_id, side):
    return hashlib.sha256((capture_id + "/" + side).encode()).hexdigest()[:32]


class Bridge:
    """The remote read happened after the request and before the reply. No symmetry assumption."""

    def __init__(self, rows):
        require(len(rows) >= 2, "clock bridge has no span")
        self.before, self.device, self.after = [], [], []
        for lo, remote, hi in rows:
            require(all(type(n) is int for n in (lo, remote, hi)) and lo <= hi, "invalid clock probe")
            if self.device:
                require(remote > self.device[-1] and lo >= self.after[-1], "clock probes out of order")
            self.before.append(lo)
            self.device.append(remote)
            self.after.append(hi)

    def host_interval(self, lo, hi):
        first = bisect.bisect_right(self.device, lo) - 1
        last = bisect.bisect_left(self.device, hi)
        require(lo <= hi and first >= 0 and last < len(self.device), "device time outside clock probes")
        return self.before[first], self.after[last]


class StampTrack:
    """Decode complete stamp blocks. Frame arguments keep the WAV's original indexing."""

    def __init__(self, samples, nonce, rate):
        first = next((i for i, x in enumerate(samples) if abs(x + 0.75) < 0.00005), None)
        require(first is not None, "missing PCM stamp")
        self.first = first
        self.times, self.next_times, self.revisions = [], [], []
        self.rate = rate
        self.valid_from = first
        cursor = first
        previous_seq = previous_frame = None
        while cursor + 61 <= len(samples):
            require(abs(samples[cursor] + 0.75) < 0.00005, "missing block in stamp channel")
            packet = bytes(round((x * 32768 - 1024) / 64) for x in samples[cursor + 1 : cursor + 61])
            body = packet[:-4]
            require(zlib.crc32(body) == int.from_bytes(packet[-4:], "little"), "stamp CRC mismatch")
            key, frame, seq, rev, xruns, sample_rate, period, now, following = _PACKET.unpack(body)
            require(
                key.hex() == nonce and rate == sample_rate and 61 <= period <= 8192,
                "stamp identity or format changed",
            )
            expected = period * 1e6 / rate
            require(abs((following - now) - expected) < 0.15 * expected, "discontinuous JACK cycle time")
            if previous_seq is None:
                self.period, self.start_frame, self.xruns = period, frame, xruns
                require(first < 3 * period, "unbounded unstamped recording prefix")
            else:
                require(self.period == period and self.xruns == xruns, "block size change or in-capture xrun")
                require(
                    frame == (previous_frame + period) % _FRAME_MODULUS and seq == previous_seq + 1,
                    "discontinuous JACK frames",
                )
                require(
                    now > self.times[-1] and abs(now - self.next_times[-1]) < 0.1 * expected,
                    "discontinuous JACK timebase",
                )
            self.times.append(now)
            self.next_times.append(following)
            self.revisions.append(rev)
            previous_frame, previous_seq = frame, seq
            cursor += period
        require(len(self.times) >= 2, "incomplete stamp track")
        self.last = min(len(samples) - 1, cursor - 1)

    def local_us(self, frame):
        require(self.first <= frame <= self.last, "frame outside stamped span")
        block, offset = divmod(frame - self.first, self.period)
        i = int(block)
        return self.times[i] + offset * (self.next_times[i] - self.times[i]) / self.period

    def local_interval(self, frame, latency):
        require(frame >= self.valid_from, "recording connections not yet witnessed at this frame")
        low, high = frame + latency[0], frame + latency[1]

        def bound(index, lower):
            t = self.local_us(index)
            block, offset = divmod(index - self.first, self.period)
            i = int(block)
            # Bound the prediction by the next observed cycle start, including
            # JACK's integer-microsecond timestamp precision.
            if i + 1 >= len(self.times):
                require(offset == 0, "presentation extends past last observed cycle start")
                other = t
            else:
                other = self.times[i] + offset * (self.times[i + 1] - self.times[i]) / self.period
            return math.floor(min(t, other)) - 1 if lower else math.ceil(max(t, other)) + 1

        return bound(low, True), bound(high, False)


def _route(ports, side, recorder=None):
    paths = []
    for i, source in enumerate(SOURCES[side], 1):
        flags, low, high, peers = ports[source][:4]
        require(flags & 2 and 0 <= low <= high, "invalid producer playback latency")
        sink = "system:playback_%d" % i
        require(ports[sink][0] & 1 and ports[sink][0] & 4, "missing physical playback input")
        if side == "host":
            require(
                source in ports[sink][3] and sink in peers, "LinkHut does not feed the physical playback port"
            )
            route = [source, sink]
        else:
            cin, cout = "crone:input_%d" % (4 + i), "crone:output_%d" % i
            require(
                cin in peers
                and ports[cin][3] == [source]
                and ports[cin][0] & 1
                and ports[cout][0] & 2
                and sink in ports[cout][3]
                and cout in ports[sink][3],
                "incomplete SuperCollider to crone playback route",
            )
            require(
                ports[cout][3] == [sink] and ports[cout][1:3] == ports[sink][1:3],
                "crone output latency disagrees with its physical playback input",
            )
            require(
                all(0 <= ports[sink][i] <= ports[cin][i] for i in (1, 2)),
                "crone input underreports its physical playback latency",
            )
            route = [source, cin, cout, sink]
        # jack_rec adds a second, zero-latency sink. JACK's source range
        # must equal the union of the ranges at its connected inputs, including
        # the recorder. Only the physical path contributes to presentation.
        physical = [p for p in peers if not (recorder and p.startswith(recorder + ":"))]
        if side == "host":
            require(
                all(ports[p][0] & 4 and ports[p][0] & 1 for p in physical),
                "unexpected LinkHut playback branch",
            )
        else:
            require(physical == [cin], "unexpected SuperCollider playback branch")
        require(
            [low, high] == [min(ports[p][1] for p in peers), max(ports[p][2] for p in peers)],
            "producer latency disagrees with its downstream inputs",
        )
        physical_range = [min(ports[p][1] for p in physical), max(ports[p][2] for p in physical)]
        paths.append(
            [(source, [flags, *physical_range])]
            + [(p, ports[p][:3]) for p in sorted(set(route[1:] + physical))]
        )
    return paths


def _recording_ports(ports, sources):
    dest = ports[sources[-1]][3]
    require(len(dest) == 1, "auxiliary port is not connected to exactly one recorder")
    match = re.fullmatch(r"(jackrec(?:-\d+)?):input(\d+)", dest[0])
    require(match is not None, "auxiliary sink is not jack_rec")
    # JACK example clients use zero- or one-based input port names depending
    # on the build. Require the complete consecutive input set in WAV order.
    first = int(match[2]) - len(sources) + 1
    require(first in (0, 1), "unexpected JACK recorder channel order")
    expected = {"%s:input%d" % (match[1], i) for i in range(first, first + len(sources))}
    require({p for p in ports if p.startswith(match[1] + ":")} == expected, "unexpected recorder ports")
    for index, source in enumerate(sources, first):
        if source is None:  # A caller can verify only the engine and stamp slots of a five-channel take.
            continue
        sink = "%s:input%d" % (match[1], index)
        require(
            sink in ports[source][3] and ports[sink][3] == [source] and ports[sink][0] & 1,
            "substituted JACK recording source",
        )
    return match[1]


def _calibration(receipt, nonce, rate):
    compressed = base64.b64decode(receipt["wav_zlib"], validate=True)
    archive = zlib.decompressobj()
    raw = archive.decompress(compressed, rate * 4 + 8192)
    require(archive.eof and not archive.unused_data, "invalid or oversized calibration WAV")
    require(hashlib.sha256(raw).hexdigest() == receipt["sha256"], "calibration WAV hash mismatch")
    with wave.open(io.BytesIO(raw), "rb") as wav:
        require(
            wav.getparams()[:4] == (2, 2, rate, rate), "calibration WAV must contain one stereo PCM16 second"
        )
        data = array.array("h")
        data.frombytes(wav.readframes(rate))
    if sys.byteorder != "little":
        data.byteswap()
    require(len(data) == 2 * rate, "truncated calibration WAV")
    pulse = list(data[::2])
    track = StampTrack([v / 32768 for v in data[1::2]], nonce, rate)
    pulse_frame = receipt["pulse_frame"]
    require(type(pulse_frame) is int and 0 <= pulse_frame < _FRAME_MODULUS, "invalid JACK pulse frame")
    start = track.first + (pulse_frame - track.start_frame) % _FRAME_MODULUS
    require(track.first <= start and start + 16 <= track.last, "pulse outside calibration window")
    reference = [16384 if b & 1 else -16384 for b in bytes.fromhex(nonce)]
    for offset in (-1, 0, 1):
        pos = start + offset
        if (
            len(pulse[pos : pos + 16]) == 16
            and all(abs(v - x) <= 2 for v, x in zip(pulse[pos : pos + 16], reference))
            and all(abs(x) <= 2 for x in pulse[:pos] + pulse[pos + 16 :])
        ):
            return track
    raise ValueError("JACK pulse and stamped frame disagree")


def _bridge_replies(timing):
    # Replay the native Q replies themselves. Each helper echoes its capture
    # nonce and request sequence. Standalone archive replay has no SSH session.
    rows = timing["probes"]
    require(2 <= len(rows) <= 150000, "invalid bridge length")
    compressed = base64.b64decode(timing["bridge_replies_zlib"], validate=True)
    decoder = zlib.decompressobj()
    lines = decoder.decompress(compressed, len(rows) * 360 + 1).splitlines()
    require(decoder.eof and not decoder.unused_data and len(lines) == len(rows), "incomplete native bridge")
    seqs = {"host": 0, "device": 0}
    for row, line in zip(rows, lines):
        replies = json.loads(line)
        require(len(replies) == len(row) == 3, "incomplete native clock bracket")
        for side, stamp, reply in zip(("host", "device", "host"), row, replies):
            require(isinstance(reply, str), "invalid native clock reply")
            op, nonce, seq, actual, rev, xruns = reply.split()
            require(
                op == "Q"
                and nonce == timing["endpoints"][side]["nonce"]
                and int(seq) > seqs[side]
                and int(actual) == stamp
                and int(rev) >= 0
                and int(xruns) >= 0,
                "clock probes disagree with original native replies",
            )
            seqs[side] = int(seq)
    return Bridge(rows)


def _witness(g, track):
    require(
        g["rate"] == track.rate
        and g["period"] == track.period
        and g["xruns"] == track.xruns
        and track.times[0] - track.period * 1e6 / track.rate <= g["at_us"] <= track.next_times[-1],
        "graph format, timestamp or xrun count disagrees with stamped PCM",
    )


def _physical_latency(ep, capture, recorder, channel):
    """The terminal path has stronger evidence requirements than the direct engine tap."""
    name = ep["name"]
    require(ep["original"]["at_us"] <= ep["before"]["at_us"] and ep["released"]["at_us"] >= ep["after"]["at_us"],
            "physical route observations do not bracket the take")
    original = presentation.physical_route(ep["original"]["ports"], name, attached=False, channel=channel)
    restored = presentation.physical_route(ep["released"]["ports"], name, attached=False, channel=channel)
    require(original == restored, "physical route not restored")
    require(ep["mixer_before"] == ep["mixer_after"], "crone identity changed")
    mixer = ep["mixer_before"]
    require(type(mixer["pid"]) is int and mixer["pid"] > 0 and mixer["start_ticks"] > 0
            and mixer["executable"].startswith("/") and re.fullmatch("[0-9a-f]{64}", mixer["sha256"])
            and str(uuid.UUID(mixer["boot_id"])) == mixer["boot_id"], "invalid crone executable identity")
    expected_sources = {"norns-crone.service": "/build/crone/crone", "norns-main.service": "/build/norns/norns"}
    local_fixture = ep["transport"][0] == "local" and mixer["source"] == "private-child"
    require(local_fixture or (mixer["source"] in expected_sources and
                              mixer["executable"].endswith(expected_sources[mixer["source"]])),
            "unidentified mixer service")
    graph_id = presentation.graph_identity(ep["original"], name, channel)
    require(graph_id[-1] in (0, mixer["pid"]), "JACK crone PID disagrees with service")
    for graph in (ep["before"], ep["after"], ep["released"], ep["calibration"]["graph"], capture):
        require(presentation.graph_identity(graph, name, channel) == graph_id, "unstable crone client identity")
    sources = [None, None, None, None, name + ":stamp"]
    sources[channel] = SOURCES["device"][channel]
    sources[channel + 2] = presentation.OUTPUT[channel]
    require(_recording_ports(capture["ports"], sources) == recorder, "incorrect physical recording channels")
    for graph, rec in ((ep["before"], None), (ep["after"], None), (ep["calibration"]["graph"], None),
                       (capture, recorder)):
        require(presentation.physical_route(graph["ports"], name, rec, channel=channel) == original, "playback route or latency changed")
    return original[0][0][1][1:3]


class Timeline:
    def __init__(self, timing, host_stamp_samples, device_stamp_samples, rate=48000, *, retain_engine=False, device_ports=None):
        self.engine_errors = [None, None]
        self.physical_errors = [None, None]
        try:
            self._load(timing, host_stamp_samples, device_stamp_samples, rate, retain_engine, device_ports)
        except (
            KeyError,
            IndexError,
            TypeError,
            OverflowError,
            struct.error,
            wave.Error,
            zlib.error,
            EOFError,
        ) as exc:
            raise ValueError("invalid or missing timing evidence: %s" % exc) from exc

    def _load(self, timing, host_stamp_samples, device_stamp_samples, rate, retain_engine, device_ports):
        require(
            type(timing["schema"]) is int and timing["schema"] in (1, 2) and timing["cleanup"].get("verified") is True and "error" not in timing,
            "incomplete timing or helper cleanup",
        )
        self.tracks, self.latencies = {}, {}
        self.bridge = _bridge_replies(timing)
        for side, samples in (("host", host_stamp_samples), ("device", device_stamp_samples)):
            ep = timing["endpoints"][side]
            nonce = identity(timing["capture_id"], side)
            require(
                ep["nonce"] == nonce and ep["rate"] == rate and ep["name"] == "strata_" + nonce[:16],
                "wrong endpoint",
            )
            track = StampTrack(samples, nonce, rate)
            calibration = _calibration(ep["calibration"], nonce, rate)
            require(
                all(
                    g["revision"] == g["end_revision"] and g["rate"] == rate and g["period"] == track.period
                    for g in (ep["before"], ep["after"], ep["calibration"]["graph"])
                ),
                "incomplete or unstable JACK graph readback",
            )
            require(track.period == ep["period"] == calibration.period, "calibration period mismatch")
            graphs = ep["graphs"]
            ports = ep["before"]["ports"]
            physical = side == "device" and timing["schema"] == 2
            # jack_rec can start its file one callback before JACK announces
            # its last connection. Keep these samples at their original indices;
            # no timing query may use an unwitnessed startup block.
            require(
                len(track.revisions) > 2 and len(set(track.revisions[2:])) == 1,
                "JACK graph changed within take",
            )
            epoch = track.revisions[-1]
            first_good = max((i + 1 for i, v in enumerate(track.revisions[:2]) if v != epoch), default=0)
            track.valid_from = track.first + first_good * track.period
            capture = graphs[str(epoch)]
            require(capture["revision"] == capture["end_revision"] == epoch, "unstable capture graph")
            _witness(capture, track)
            require(
                ep["before"]["at_us"] <= calibration.times[0]
                and calibration.next_times[-2] <= track.times[0]
                and track.times[-1] <= ep["after"]["at_us"],
                "graph snapshots do not bracket the recordings",
            )
            cal_graph = ep["calibration"]["graph"]
            require(
                cal_graph["revision"] == cal_graph["end_revision"]
                and set(calibration.revisions[2:]) == {cal_graph["revision"]},
                "unobserved calibration graph",
            )
            _witness(cal_graph, calibration)
            _recording_ports(cal_graph["ports"], [ep["name"] + ":cal", ep["name"] + ":stamp"])
            self.tracks[side] = track
            if physical:
                name = ep["name"]
                snapshots = [ep["before"], cal_graph, capture, ep["after"]]
                snapshots.extend(ep[phase] for phase in ("original", "released") if phase in ep)
                require(all(graph["revision"] == graph["end_revision"] and graph["rate"] == rate
                            and graph["period"] == track.period for graph in snapshots), "unstable capture graph")
                slots = [None, None, None, None, name + ":stamp"]
                recorder = _recording_ports(capture["ports"], slots)
                latencies = [None, None]
                for channel, source in enumerate(SOURCES[side]):
                    try:
                        engine_id = presentation.engine_identity(ep["before"], name, channel)
                        require(all(presentation.engine_identity(graph, name, channel) == engine_id for graph in snapshots),
                                "unstable SuperCollider registration or stamp")
                        inputs = slots.copy()
                        inputs[channel] = source
                        _recording_ports(capture["ports"], inputs)
                        require(device_ports is None or device_ports[channel] == source, "wrong declared engine channel")
                    except (ValueError, KeyError, IndexError, TypeError) as exc:
                        self.engine_errors[channel] = str(exc)
                        continue
                    try:
                        require(device_ports is None or device_ports[channel + 2] == presentation.OUTPUT[channel],
                                "wrong declared physical channel")
                        latencies[channel] = _physical_latency(ep, capture, recorder, channel)
                    except (ValueError, KeyError, IndexError, TypeError, AttributeError) as exc:
                        self.physical_errors[channel] = "unqualified physical playback: " + str(exc)
                if all(self.engine_errors):
                    raise ValueError(self.engine_errors[0])
                if not retain_engine:
                    for error in self.engine_errors + self.physical_errors:
                        if error is not None:
                            raise ValueError(error)
                if any(value is not None for value in latencies):
                    self.latencies[side] = latencies
            else:
                base = _route(ports, side)
                recorder = _recording_ports(capture["ports"], SOURCES[side] + [ep["name"] + ":stamp"])
                require(_route(ep["after"]["ports"], side) == _route(capture["ports"], side, recorder) == base,
                        "playback route or latency changed")
                self.latencies[side] = [path[0][1][1:3] for path in base]
        host = self.tracks["host"]
        slope = (
            max(max(b - a, c - a) for a, b, c in zip(host.times, host.next_times, host.times[1:]))
            / host.period
        )
        predicted = max(abs(a - b) for a, b in zip(host.times[1:], host.next_times))
        lo, hi = self.latencies["host"][0]
        self.host_uncertainty = math.ceil((hi - lo) * slope + 2 * predicted) + 4

    def host_presentation(self, frame):
        bounds = self.tracks["host"].local_interval(frame, self.latencies["host"][0])
        require(bounds[1] - bounds[0] <= LIMIT_US, "host playback uncertainty above 10 ms")
        return bounds

    def device_presentation(self, frame, channel=0):
        require(
            type(channel) is int and 0 <= channel < len(SOURCES["device"]), "unknown device recording channel"
        )
        bounds = self.tracks["device"].local_interval(frame, self.latencies["device"][channel])
        hosts = self.bridge.host_interval(*bounds)
        require(
            hosts[1] - hosts[0] + self.host_uncertainty <= LIMIT_US, "device playback uncertainty above 10 ms"
        )
        return hosts

    def device_frame_bounds(self, host_bounds, channel=0):
        require(
            type(channel) is int and 0 <= channel < len(SOURCES["device"]), "unknown device recording channel"
        )
        return self._device_frame_bounds(host_bounds, self.latencies["device"][channel])

    def engine_frame_bounds(self, host_bounds, channel=0):
        """Bound capture coverage on the device clock without assigning a playback time."""
        return self._device_frame_bounds(host_bounds, (0, 0))

    def _device_frame_bounds(self, host_bounds, latency):
        lo, hi = host_bounds
        require(math.isfinite(lo) and math.isfinite(hi) and lo <= hi, "reversed host interval")
        bridge = self.bridge
        a = bisect.bisect_right(bridge.after, lo) - 1
        b = bisect.bisect_left(bridge.before, hi)
        require(a >= 0 and b < len(bridge.device), "host times outside clock probes")
        track = self.tracks["device"]
        low_latency, high_latency = latency

        def invert(t):
            idx = bisect.bisect_right(track.times, t) - 1
            require(0 <= idx < len(track.times) - 1, "host event outside stamped device WAV")
            begin = track.first + idx * track.period
            elapsed = t - track.times[idx]
            possibilities = [
                begin + elapsed * track.period / (end - track.times[idx])
                for end in (track.next_times[idx], track.times[idx + 1])
            ]
            return min(possibilities), max(possibilities)

        first = math.floor(invert(bridge.device[a] - 1)[0] - high_latency)
        last = math.ceil(invert(bridge.device[b] + 1)[1] - low_latency)
        require(
            first >= track.valid_from and last <= track.last, "presentation precedes captured device samples"
        )
        require(
            (last - first) * 1e6 / track.rate <= LIMIT_US, "combined presentation uncertainty above 10 ms"
        )
        return first, last


class LocalJack:
    """An existing local JACK server (also used for two-computer-equivalent private graph tests)."""

    def __init__(self, server=None, mixer_pid=None):
        self.mixer_pid = mixer_pid
        self.env = dict(os.environ, JACK_NO_START_SERVER="1")
        if server is not None:
            self.env["JACK_DEFAULT_SERVER"] = server

    @property
    def identity(self):
        return ["local", socket.gethostname(), self.env.get("JACK_DEFAULT_SERVER", "default")]

    def command(self, argv):
        return list(argv)

    def run(self, argv, **kwargs):
        return subprocess.run(self.command(argv), env=self.env, check=True, timeout=8, **kwargs)

    def spawn(self, argv, **kwargs):
        return subprocess.Popen(self.command(argv), env=self.env, **kwargs)

    def read_calibration(self, path):
        return Path(path).read_bytes()


class DeviceJack(LocalJack):
    def __init__(self, device):
        super().__init__()
        self.device = device

    @property
    def identity(self):
        return ["ssh", self.device.target, "default"]

    def command(self, argv):
        return [
            "ssh",
            "-T",
            "-o",
            "BatchMode=yes",
            "-o",
            "ConnectTimeout=3",
            "-o",
            "ServerAliveInterval=2",
            "-o",
            "ServerAliveCountMax=2",
            self.device.target,
            "exec env JACK_NO_START_SERVER=1 " + shlex.join(argv),
        ]

    def read_calibration(self, path):
        return self.run(["cat", path], capture_output=True).stdout


# The shell owns this directory, its compiler, the native client's lifetime
# and precisely these files. Closing stdin or losing the host heartbeat retires
# the client even when the controlling Python process has been killed.
_RUN = r"""
set -eu
umask 077
dir=$1; token=$2
mkdir -- "$dir"
inode=$(stat -c '%d:%i' -- "$dir")
printf '%s\n' "$token" > "$dir/owner"
printf '%s\n' "$$" > "$dir/supervisor"
cleanup() {
  if [ "$(stat -c '%d:%i' -- "$dir")" = "$inode" ] && [ "$(cat "$dir/owner")" = "$token" ]; then
    rm -f -- "$dir/stamp.c" "$dir/stamp" "$dir/cal.wav" "$dir/probe.bits" "$dir/supervisor" "$dir/owner"
    rmdir -- "$dir"
  fi
}
trap cleanup EXIT
trap 'exit 2' HUP TERM
printf '%s' "$5" > "$dir/stamp.c"
timeout -k 1 20 cc -std=c11 -O2 -Wall -Wextra -Werror "$dir/stamp.c" -o "$dir/stamp" -l:libjack.so.0
if [ "$6" = device ]; then
  python3 -c 'import hashlib, sys; n=bytes.fromhex(sys.argv[1]); sys.stdout.buffer.write(b"".join(hashlib.shake_256(n+b"/presentation/"+bytes([c])).digest(1<<20) for c in range(2)))' "$4" > "$dir/probe.bits"
  timeout -k 1 175 "$dir/stamp" "$3" "$4" "$dir/probe.bits"
else
  timeout -k 1 175 "$dir/stamp" "$3" "$4"
fi
"""


_RECOVER = r"""
set -eu
dir=$1
test -e "$dir" || exit 0
test -d "$dir" && test ! -L "$dir"
test "$(cat "$dir/owner")" = "$2"
pid=$(cat "$dir/supervisor")
case $pid in ''|*[!0-9]*) exit 1;; esac
if kill -0 "$pid" 2>/dev/null; then exit 1; fi
rm -f -- "$dir/stamp.c" "$dir/stamp" "$dir/cal.wav" "$dir/probe.bits" "$dir/supervisor" "$dir/owner"
rmdir -- "$dir"
"""


class _Endpoint:
    def __init__(self, pair, side, transport):
        self.pair, self.side, self.transport = pair, side, transport
        self.nonce = identity(pair.capture_id, side)
        self.name = "strata_" + self.nonce[:16]
        self.directory = "/tmp/strata-lstamp-" + uuid.uuid4().hex
        self.token = uuid.uuid4().hex
        self.stage = pair.folder / (side + "-cal.wav")
        self.record = {
            "nonce": self.nonce,
            "name": self.name,
            "directory": self.directory,
            "owner": self.token,
            "transport": transport.identity,
            "graphs": {},
            "calibration": {},
        }
        self.process = None
        self.log = self.graph_log = None
        self.lock = threading.Lock()
        self.pending = b""
        self.seq = 0

    def preflight(self):
        self.transport.run(
            [
                "sh",
                "-c",
                'for p in cc jack_rec jack_lsp timeout stat; do command -v "$p" >/dev/null || exit 1; done',
            ]
        )
        # Resolve all compiler and JACK runtime symbols on both machines
        # before either helper registers ports or a recorder starts.
        self.transport.run(
            ["cc", "-std=c11", "-O2", "-Werror", "-x", "c", "-", "-l:libjack.so.0", "-o", "/dev/null"],
            input=self.pair.source,
            capture_output=True,
        )
        ports = self.transport.run(["jack_lsp"], capture_output=True, text=True).stdout.splitlines()
        require(all(s in ports for s in SOURCES[self.side]), "missing %s JACK source" % self.side)
        require(
            not any(
                p.startswith("strata_") and re.fullmatch(r"strata_[0-9a-f]{16}:(cal|stamp)", p) for p in ports
            ),
            "another stamp helper still owns this graph",
        )
        self.transport.run(["test", "!", "-e", self.directory])

    def spawn(self):
        self.log = open(new_evidence(self.pair.folder / (self.side + "-helper.log")), "ab", buffering=0)
        self.graph_log = open(
            new_evidence(self.pair.folder / (self.side + "-graphs.jsonl")), "a", buffering=1
        )
        self.process = self.transport.spawn(
            [
                "sh",
                "-c",
                _RUN,
                "stamp",
                self.directory,
                self.token,
                self.name,
                self.nonce,
                self.pair.source.decode(),
                self.side,
            ],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self.log,
            bufsize=0,
        )

    def line(self, seconds):
        end = time.monotonic() + seconds
        while b"\n" not in self.pending:
            remaining = end - time.monotonic()
            require(
                remaining > 0 and select.select([self.process.stdout], [], [], remaining)[0],
                self.side + " stamp helper timed out",
            )
            part = os.read(self.process.stdout.fileno(), 65536)
            require(part and len(self.pending) < 2000000, self.side + " stamp helper closed or invalid reply")
            self.pending += part
        line, self.pending = self.pending.split(b"\n", 1)
        return line.decode()

    def ready(self):
        tag, nonce, pid, rate, period = self.line(24).split()
        require(tag == "READY" and nonce == self.nonce, "wrong JACK helper")
        self.record.update(pid=int(pid), rate=int(rate), period=int(period))

    def ask(self, op, *, full=False):
        with self.lock:
            self.seq += 1
            command = "%s %s %d" % (op, self.nonce, self.seq)
            self.process.stdin.write((command + "\n").encode())
            answer = self.line(2)
            require(answer.startswith(command + " "), "wrong timing endpoint or request")
            return answer if full else answer[len(command) + 1 :]

    def graph(self):
        for _ in range(4):
            graph = json.loads(self.ask("G"))
            if graph["revision"] == graph["end_revision"]:
                self.record["graphs"][str(graph["revision"])] = graph
                self.graph_log.write(json.dumps(graph, separators=(",", ":")) + "\n")
                return graph
        raise ValueError("unstable " + self.side + " JACK graph")

    def mixer_identity(self, graph):
        presentation.graph_identity(graph, self.name)
        supplied = self.transport.mixer_pid
        # The private harness owns its launched process. On norns, read the
        # actual active systemd unit. The unified image runs norns under its
        # websocket wrapper, while the older image directly supervises crone.
        script = """import hashlib, json, os, subprocess, sys
from pathlib import Path
def select():
    if sys.argv[1]:
        return int(sys.argv[1]), "private-child"
    candidates = []
    for unit, exe in (("norns-crone.service", "/build/crone/crone"),
                      ("norns-main.service", "/build/norns/norns")):
        result = subprocess.run(["systemctl", "show", "-p", "MainPID", "--value", unit],
                                capture_output=True, text=True)
        value = result.stdout.strip()
        if result.returncode or not value.isdigit() or int(value) == 0:
            continue
        main = int(value)
        path = Path("/proc") / value
        children = (path/"task"/value/"children").read_text().split()
        for pid in [main] + list(map(int, children)):
            if os.path.realpath("/proc/%s/exe" % pid).endswith(exe):
                candidates.append((pid, unit))
    if len(candidates) != 1:
        raise ValueError("could not identify one stock norns mixer service process")
    return candidates[0]
pid, source = select()
p = Path('/proc') / str(pid)
def identity():
    return os.readlink(p/'exe'), int((p/'stat').read_text().rsplit(')', 1)[1].split()[19])
exe, start = identity()
with (p/'exe').open('rb') as file:
    h = hashlib.sha256()
    for buf in iter(lambda:file.read(1048576), b''):
        h.update(buf)
if select() != (pid, source) or identity() != (exe, start):
    raise RuntimeError('crone service changed during readback')
print(json.dumps(dict(executable=exe, start_ticks=start, sha256=h.hexdigest(), pid=pid, source=source,
                      boot_id=Path('/proc/sys/kernel/random/boot_id').read_text().strip())))
"""
        result = self.transport.run(["python3", "-c", script, str(supplied or "")], capture_output=True, text=True)
        identity = json.loads(result.stdout)
        require(graph["crone_pid"] in (0, identity["pid"]), "JACK and service identify different crone processes")
        return identity

    def calibrate(self):
        ports = [self.name + ":cal", self.name + ":stamp"]
        path = self.directory + "/cal.wav"
        record = self.transport.spawn(
            ["timeout", "-k", "1", "4", "jack_rec", "-b", "16", "-d", "1", "-f", path, *ports],
            stdin=subprocess.DEVNULL,
            stdout=self.log,
            stderr=self.log,
        )
        try:
            end = time.monotonic() + 1
            while time.monotonic() < end:
                graph = self.graph()
                if graph["ports"][ports[-1]][3]:
                    _recording_ports(graph["ports"], ports)
                    break
                time.sleep(0.01)
            else:
                raise ValueError("calibration recorder never connected")
            frame = int(self.ask("C"))
            require(record.wait(timeout=6) == 0, "calibration recorder failed")
            new_evidence(self.stage).write_bytes(self.transport.read_calibration(path))
        finally:
            if record.poll() is None:
                record.terminate()
                record.wait(timeout=6)
        rate = self.record["rate"]
        raw = self.stage.read_bytes()
        result = {
            "path": str(self.stage.relative_to(self.pair.rig.out)),
            "sha256": hashlib.sha256(raw).hexdigest(),
            "pulse_frame": frame,
            "wav_zlib": base64.b64encode(zlib.compress(raw)).decode(),
            "graph": graph,
        }
        _calibration(result, self.nonce, rate)
        self.record["calibration"] = result

    def close(self):
        process = self.process
        if process is not None:
            try:
                if process.poll() is None and "pid" in self.record:
                    try:
                        self.ask("X")
                    except (ValueError, OSError):
                        pass  # Closing stdin also retires the native process.
            finally:
                process.stdin.close()
                try:
                    process.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    process.terminate()
                    process.wait(timeout=4)
                process.stdout.close()
                self.record["exit"] = process.returncode
        if self.graph_log is not None:
            self.graph_log.close()
        if self.log is not None:
            self.log.close()
        # A lost SSH connection cannot prove remote removal.
        self.transport.run(["test", "!", "-e", self.directory])
        names = self.transport.run(["jack_lsp"], capture_output=True, text=True).stdout.splitlines()
        require(not any(p.startswith(self.name + ":") for p in names), "stamp JACK port survived cleanup")


def _receipt_writer(path):
    # Allocate the evidence name once per run, then atomically advance only
    # this run's document. During recovery, preserve its previous version.
    target = new_evidence(path)

    def publish(record):
        tmp = new_evidence(target.with_suffix(".tmp"))
        tmp.write_text(json.dumps(record, separators=(",", ":")))
        os.replace(tmp, target)

    return publish


class TimingPair:
    """Own one stamped auxiliary port on each endpoint and its bracketed clock bridge."""

    def __init__(self, rig, capture_id, *, host=None, device=None):
        require(isinstance(capture_id, str) and 0 < len(capture_id) <= 200, "invalid capture identity")
        self.rig, self.capture_id = rig, capture_id
        self.source = SOURCE.read_bytes()
        self.folder = Path(rig.out, "sliced-link-timing", identity(capture_id, "run"))
        self.endpoints = {
            side: _Endpoint(self, side, transport)
            for side, transport in (
                ("host", host or LocalJack()),
                ("device", device or DeviceJack(rig.device)),
            )
        }
        self.host_port = self.endpoints["host"].name + ":stamp"
        self.device_port = self.endpoints["device"].name + ":stamp"
        self.record = {
            "schema": 2,
            "capture_id": capture_id,
            "source_sha256": hashlib.sha256(self.source).hexdigest(),
            "probes": [],
            "endpoints": {k: e.record for k, e in self.endpoints.items()},
            "cleanup": {"verified": False},
        }
        self.stop = threading.Event()
        self.thread = None
        self.finished = False

    def host_now(self):
        # Read JACK in the process that opened this specific graph. Some
        # libjack builds have no clock provider before client_open.
        return int(self.endpoints["host"].ask("Q").split()[0])

    def save(self):
        self.publish(self.record)

    def __enter__(self):
        # A crashed controller can leave a receipt even after helper watchdogs
        # have retired both clients. Resolve that ownership before starting.
        root = self.folder.parent
        for owner_path in sorted(root.glob("*/owner.json")):
            path = owner_path.with_name("receipt.json")
            old = json.loads((path if path.exists() else owner_path).read_text())
            if not old.get("cleanup", {}).get("verified"):
                self.recover(path)
        self.folder.mkdir(parents=True, exist_ok=False)
        # The immutable ownership journal survives loss of the controller
        # between archiving and publishing a recovered receipt.
        _receipt_writer(self.folder / "owner.json")(self.record)
        self.publish = _receipt_writer(self.folder / "receipt.json")
        self.save()
        try:
            for ep in self.endpoints.values():
                ep.preflight()
            for ep in self.endpoints.values():
                ep.spawn()
            for ep in self.endpoints.values():
                ep.ready()
                if ep.side == "device":
                    original = ep.record["original"] = ep.graph()
                    presentation.physical_route(original["ports"], ep.name, attached=False)
                    ep.record["mixer_before"] = ep.mixer_identity(original)
                    require(ep.ask("P") == "0", "could not attach the stereo engine-input challenge")
                ep.record["before"] = ep.graph()
                if ep.side == "device":
                    presentation.physical_route(ep.record["before"]["ports"], ep.name)
                else:
                    _route(ep.record["before"]["ports"], ep.side)
            self.thread = threading.Thread(target=self._probe_loop, daemon=True)
            self.thread.start()
            for ep in self.endpoints.values():
                ep.calibrate()
            self.save()
            return self
        except BaseException as exc:
            self.record["error"] = str(exc)
            self.__exit__(type(exc), exc, None)
            raise

    def recover(self, path):
        """Check a previous owned receipt, including one in an earlier run folder."""
        path = Path(path)
        source = path if path.exists() else path.with_name("owner.json")
        old = json.loads(source.read_text())
        require(
            old["schema"] in (1, 2) and not old["cleanup"].get("verified"), "not an outstanding timing receipt"
        )
        for side, ep in self.endpoints.items():
            prior = old["endpoints"][side]
            nonce = identity(old["capture_id"], side)
            require(
                prior["transport"] == ep.transport.identity
                and prior["name"] == "strata_" + nonce[:16]
                and prior["nonce"] == nonce
                and re.fullmatch(r"/tmp/strata-lstamp-[0-9a-f]{32}", prior["directory"])
                and re.fullmatch(r"[0-9a-f]{32}", prior["owner"]),
                "unverified prior endpoint ownership",
            )
            ports = ep.transport.run(["jack_lsp"], capture_output=True, text=True).stdout.splitlines()
            require(
                not any(p.startswith(prior["name"] + ":") for p in ports), "prior timing helper still active"
            )
            # The wrapper normally removes its own files. After a process-group
            # kill, clean its fixed manifest only if its supervisor is gone.
            ep.transport.run(["sh", "-c", _RECOVER, "recover", prior["directory"], prior["owner"]])
        old["cleanup"] = {"verified": True, "recovered": True}
        old.setdefault("error", "controller interrupted")
        _receipt_writer(path)(old)

    def _probe_loop(self):
        try:
            last_host = 0
            with open(new_evidence(self.folder / "bridge.jsonl"), "a", buffering=1) as log:
                while not self.stop.is_set():
                    replies = [
                        self.endpoints[side].ask("Q", full=True) for side in ("host", "device", "host")
                    ]
                    row = [int(reply.split()[3]) for reply in replies]
                    after = row[-1]
                    revision = int(replies[1].split()[4])
                    self.record["probes"].append(row)
                    log.write(json.dumps(replies, separators=(",", ":")) + "\n")
                    if str(revision) not in self.endpoints["device"].record["graphs"]:
                        self.endpoints["device"].graph()
                    if after - last_host >= 10000:
                        _, rev, _ = self.endpoints["host"].ask("Q").split()
                        if rev not in self.endpoints["host"].record["graphs"]:
                            self.endpoints["host"].graph()
                        last_host = after
                    self.stop.wait(0.0015)
        except Exception as exc:
            self.record["error"] = "clock bridge: " + str(exc)
            self.stop.set()

    def finish(self):
        if not self.finished:
            for ep in self.endpoints.values():
                ep.record["after"] = ep.graph()
                if ep.side == "device":
                    ep.record["mixer_after"] = ep.mixer_identity(ep.record["after"])
                    require(ep.ask("U") == "0", "could not disconnect the stereo engine-input challenge")
                    restored = ep.record["released"] = ep.graph()
                    require(presentation.physical_route(restored["ports"], ep.name, attached=False) ==
                            presentation.physical_route(ep.record["original"]["ports"], ep.name, attached=False),
                            "stock playback route changed during capture")
            self.stop.set()
            self.thread.join(timeout=5)
            require(not self.thread.is_alive(), "clock sampler did not stop")
            self.record["bridge_replies_zlib"] = base64.b64encode(
                zlib.compress((self.folder / "bridge.jsonl").read_bytes())
            ).decode()
            self.finished = True
            self.save()
        return self.record

    def __exit__(self, typ, value, tb):
        errors = {}
        finish_error = None
        try:
            if typ is None and not self.finished:
                self.finish()
            elif typ is not None:
                self.record.setdefault("error", str(value))
        except Exception as exc:
            finish_error = str(exc)
            self.record.setdefault("error", "finish: " + finish_error)
        finally:
            self.stop.set()
            if self.thread:
                self.thread.join(timeout=5)
            for side, ep in self.endpoints.items():
                try:
                    ep.close()
                except Exception as exc:
                    errors[side] = str(exc)
            self.record["cleanup"] = {"verified": not errors, "errors": errors}
            self.save()
        if typ is None and (errors or finish_error):
            raise ValueError("timing finish or cleanup: %s" % (errors or finish_error))
