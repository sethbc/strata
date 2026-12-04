"""Local checks of section 12.2's JACK capture and bounded clock conversion."""

from contextlib import ExitStack
import array
import base64
import copy
import hashlib
import io
import json
import sys
import signal
import shutil
import wave
import os
from pathlib import Path
import subprocess
import tempfile
import time
from types import SimpleNamespace
import uuid
import struct
import unittest
import zlib

from rig import new_evidence
import sliced_link_time as timing


def stamps(nonce, base, start_us, blocks=360, period=64, rev=7, xrun_at=None, jump_at=None):
    result = []
    for i in range(blocks):
        current = start_us + round(i * period * 1e6 / 48000)
        following = start_us + round((i + 1) * period * 1e6 / 48000)
        if jump_at is not None and i >= jump_at:
            current += 30000
            following += 30000
        xruns = 8 + int(xrun_at is not None and i >= xrun_at)
        body = struct.pack(
            "<16s6I2Q",
            bytes.fromhex(nonce),
            (base + i * period) % (1 << 32),
            i + 1,
            rev,
            xruns,
            48000,
            period,
            current,
            following,
        )
        packet = body + struct.pack("<I", zlib.crc32(body))
        samples = [-0.75] + [(1024 + 64 * b) / 32768 for b in packet]
        result.extend(samples + [0.0] * (period - len(samples)))
    return result


class TimeMath(unittest.TestCase):
    def test_asymmetric_requests_bound_the_event_without_a_midpoint_assumption(self):
        b = timing.Bridge([[1000, 5000, 4000], [4500, 6000, 4700], [5000, 7000, 9200], [9500, 8000, 9700]])
        self.assertEqual(b.host_interval(6500, 6500), (4500, 9200))
        with self.assertRaises(ValueError):
            b.host_interval(4999, 5500)
        with self.assertRaises(ValueError):
            timing.Bridge([[2, 9, 4], [3, 10, 5]])
        with self.assertRaises(ValueError):
            timing.Bridge([[2, 9, 4], [5, 8, 6]])

    @unittest.skipUnless(sys.platform.startswith("linux") and shutil.which("cc"), "requires Linux C compiler")
    def test_native_pulse_at_zero_and_across_rollover(self):
        driver = r"""
#define main stamp_main
#include "sliced_link_stamp.c"
#undef main
int main(void) {
    const frames targets[] = {0, UINT32_MAX - 3};
    for (unsigned i = 0; i < sizeof(nonce); i++) nonce[i] = i;
    for (unsigned trial = 0; trial < 3; trial++) {
        frames at = trial ? targets[trial - 1] : 0;
        if (trial) schedule_pulse(at);
        for (unsigned block = 0; block < 2; block++) {
            frames frame = block ? 0 : UINT32_MAX - 63;
            float samples[64] = {0};
            emit_pulse(samples, frame, 64);
            for (unsigned i = 0; i < 64; i++) {
                frames offset = frame + i - at;
                float expected = trial && offset < 16 ? (offset & 1 ? 0.5f : -0.5f) : 0;
                if (samples[i] != expected) return 1;
            }
        }
    }
    return 0;
}
"""
        with tempfile.TemporaryDirectory() as folder:
            executable = new_evidence(Path(folder) / "pulse-test")
            subprocess.run(
                ["cc", "-std=c11", "-ffunction-sections", "-Wl,--gc-sections", "-I", str(timing.SOURCE.parent),
                 "-x", "c", "-", "-o", str(executable)],
                input=driver, text=True, check=True, capture_output=True,
            )
            subprocess.run([str(executable)], check=True)

    def test_capture_rejects_wrong_nonce_crc_gaps_and_mid_capture_xruns(self):
        nonce = "ab" * 16
        data = stamps(nonce, 640, 2000000, blocks=8)
        track = timing.StampTrack(data, nonce, 48000)
        self.assertEqual(track.local_us(640 - 640 + 64 * 3), 2004000)
        for corrupt in ("nonce", "crc", "skip", "xrun", "timejump"):
            with self.subTest(corrupt=corrupt), self.assertRaises(ValueError):
                changed = data[:]
                if corrupt == "crc":
                    changed[64 * 3 + 22] += 64 / 32768
                if corrupt == "skip":
                    del changed[64 * 3 : 64 * 4]
                if corrupt == "xrun":
                    changed = stamps(nonce, 640, 2000000, blocks=8, xrun_at=3)
                if corrupt == "timejump":
                    changed = stamps(nonce, 640, 2000000, blocks=8, jump_at=3)
                timing.StampTrack(changed, "01" * 16 if corrupt == "nonce" else nonce, 48000)


def timeline_inputs(capture="offset-and-asymmetry", *, recording_frame=640, calibration_frame=64):
    timing_data = {
        "schema": 1,
        "capture_id": capture,
        "cleanup": {"verified": True},
        "endpoints": {},
        "probes": [[i - 60, i + 1234567, i + 1100] for i in range(1998000, 2530000, 2000)],
    }
    samples = []
    for side in ("host", "device"):
        nonce = timing.identity(capture, side)
        name = "strata_" + nonce[:16]
        srcs = timing.SOURCES[side]

        def graph(kind):
            rev = {"before": 3, "cal": 4, "capture": 7}[kind]
            ports = {}
            for i, src in enumerate(srcs, 1):
                sink = "system:playback_%d" % i
                lat = [64 * i, 64 * i + 12]
                if side == "host":
                    ports[src] = [2, *lat, [sink]]
                    ports[sink] = [5, *lat, [src]]
                else:
                    cin = "crone:input_%d" % (i + 4)
                    cout = "crone:output_%d" % i
                    ports[src] = [2, *lat, [cin]]
                    ports[cin] = [1, *lat, [src]]
                    ports[cout] = [2, *lat, [sink]]
                    ports[sink] = [5, *lat, [cout]]
            ports[name + ":cal"] = [2, 0, 0, []]
            ports[name + ":stamp"] = [2, 0, 0, []]
            if kind != "before":
                sources = ([name + ":cal"] if kind == "cal" else srcs) + [name + ":stamp"]
                for i, src in enumerate(sources, 1):
                    rec = "jackrec:input%d" % i
                    ports[rec] = [1, 0, 0, [src]]
                    ports[src][3].append(rec)
                    ports[src][1] = 0
            start = 2000000 + (1234567 if side == "device" else 0)
            at = {"before": 900000, "cal": 1100000, "capture": start + 20000}[kind]
            return dict(revision=rev, end_revision=rev, at_us=at, rate=48000, period=64, xruns=8, ports=ports)

        cal_aux = stamps(nonce, calibration_frame, 1000000, blocks=750, rev=4)
        pulse = [0] * 48000
        pulse[16000:16016] = [16384 if x & 1 else -16384 for x in bytes.fromhex(nonce)]
        interleaved = array.array("h")
        for p, v in zip(pulse, cal_aux):
            interleaved.extend((p, round(v * 32768)))
        if sys.byteorder != "little":
            interleaved.byteswap()
        buf = io.BytesIO()
        with wave.open(buf, "wb") as wav:
            wav.setparams((2, 2, 48000, 0, "NONE", ""))
            wav.writeframes(interleaved.tobytes())
        raw = buf.getvalue()
        cal = {
            "sha256": hashlib.sha256(raw).hexdigest(),
            "wav_zlib": base64.b64encode(zlib.compress(raw)).decode(),
            "graph": graph("cal"),
            "pulse_frame": (calibration_frame + 16000) % (1 << 32),
        }
        timing_data["endpoints"][side] = {
            "nonce": nonce,
            "name": name,
            "rate": 48000,
            "period": 64,
            "calibration": cal,
            "before": graph("before"),
            "after": graph("before"),
            "graphs": {"7": graph("capture")},
        }
        timing_data["endpoints"][side]["after"]["at_us"] = 5000000
        samples.append(stamps(nonce, recording_frame, 2000000 + (1234567 if side == "device" else 0)))
    bind_probes(timing_data)
    return timing_data, samples


def bind_probes(record):
    lines = []
    for i, (lo, remote, hi) in enumerate(record["probes"]):
        replies = []
        for side, seq, stamp in (("host", 2 * i + 1, lo), ("device", i + 1, remote), ("host", 2 * i + 2, hi)):
            ep = record["endpoints"][side]
            replies.append("Q %s %s %s 7 8" % (ep["nonce"], seq, stamp))
        lines.append(json.dumps(replies) + "\n")
    record["bridge_replies_zlib"] = base64.b64encode(zlib.compress("".join(lines).encode())).decode()


class TimelineControls(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.record, cls.samples = timeline_inputs()

    def test_absolute_offset_asymmetric_bridge_and_each_output_latency(self):
        t = timing.Timeline(self.record, *self.samples)
        frame = 6000
        lo, hi = t.device_presentation(frame, channel=1)
        actual = 2000000 + (frame + 128) * 1e6 / 48000
        self.assertLess(lo, actual)
        self.assertGreater(hi, actual + 12 * 1e6 / 48000)
        h = t.host_presentation(frame)
        for i in (0, 1):
            a, b = t.device_frame_bounds(h, channel=i)
            self.assertLessEqual(a, frame - i * 64)
            self.assertGreaterEqual(b, frame - i * 64)
        with self.assertRaises(ValueError):
            t.device_frame_bounds((h[0] - 30000, h[1]))

    def test_native_frame_wrap_keeps_both_clocks_and_calibration(self):
        limit = 1 << 32
        ordinary, controls = timeline_inputs()
        wrapped, samples = timeline_inputs(recording_frame=limit - 64 * 4, calibration_frame=limit - 16000)
        baseline = timing.Timeline(ordinary, *controls)
        measured = timing.Timeline(wrapped, *samples)
        self.assertEqual(measured.host_presentation(8000), baseline.host_presentation(8000))
        for channel in (0, 1):
            self.assertEqual(measured.device_presentation(8000, channel), baseline.device_presentation(8000, channel))
        endpoint = wrapped["endpoints"]["device"]
        calibration = endpoint["calibration"]
        self.assertEqual(calibration["pulse_frame"], 0)
        for invalid in (-limit, limit, 0.0, False, limit - 16001, 64):
            with self.subTest(pulse_frame=invalid), self.assertRaises(ValueError):
                timing._calibration(dict(calibration, pulse_frame=invalid), endpoint["nonce"], 48000)

    def test_native_frame_wrap_requires_exact_next_block(self):
        nonce = "ab" * 16
        limit = 1 << 32
        before = stamps(nonce, limit - 128, 1000000, blocks=2)
        for invalid in (64, limit - 64, limit - 128):
            # Keep consecutive sequence numbers and timestamps across the splice.
            after = stamps(nonce, invalid - 128, 1000000, blocks=4)[128:]
            with self.subTest(frame=invalid), self.assertRaisesRegex(ValueError, "discontinuous JACK frames"):
                timing.StampTrack(before + after, nonce, 48000)

    def test_graphs_bridge_and_interrupt_must_belong_to_the_same_take(self):
        for fault in (
            "at_us",
            "period",
            "rate",
            "xruns",
            "shift",
            "nonce",
            "sequence",
            "null",
            "sink",
            "branch",
            "error",
        ):
            with self.subTest(fault=fault), self.assertRaises(ValueError):
                r = copy.deepcopy(self.record)
                ep = r["endpoints"]["device"]
                if fault in ("at_us", "period", "rate", "xruns"):
                    ep["graphs"]["7"][fault] += 120000000 if fault == "at_us" else 9
                if fault == "shift":
                    for row in r["probes"]:
                        row[1] += 35000
                if fault in ("nonce", "sequence", "null"):
                    lines = zlib.decompress(base64.b64decode(r["bridge_replies_zlib"])).decode().splitlines()
                    replies = json.loads(lines[30])
                    bits = replies[1].split()
                    bits[1 if fault == "nonce" else 2] = "0"
                    replies[1] = None if fault == "null" else " ".join(bits)
                    lines[30] = json.dumps(replies)
                    r["bridge_replies_zlib"] = base64.b64encode(
                        zlib.compress(("\n".join(lines) + "\n").encode())
                    ).decode()
                if fault in ("sink", "branch"):
                    for g in [ep["before"], ep["graphs"]["7"], ep["after"]]:
                        if fault == "sink":
                            g["ports"]["system:playback_1"][2] += 1792
                        else:
                            g["ports"]["crone:output_1"][3].append("jackrec:alternate")
                if fault == "error":
                    r["error"] = ""
                timing.Timeline(r, *self.samples).device_presentation(6000)

    def test_lost_and_substituted_evidence_is_unresolved(self):
        for fault in (
            "nonce",
            "port",
            "latency",
            "calibration-hash",
            "pulse",
            "missing-bridge",
            "wide-bridge",
            "cleanup",
        ):
            with self.subTest(fault=fault), self.assertRaises(ValueError):
                r = copy.deepcopy(self.record)
                ep = r["endpoints"]["device"]
                if fault == "nonce":
                    ep["nonce"] = "ff" * 16
                if fault == "port":
                    ep["graphs"]["7"]["ports"]["jackrec:input1"][3] = ["SuperCollider:out_2"]
                if fault == "latency":
                    ep["graphs"]["7"]["ports"]["SuperCollider:out_2"][2] += 64
                if fault == "calibration-hash":
                    ep["calibration"]["sha256"] = "0" * 64
                if fault == "pulse":
                    ep["calibration"]["pulse_frame"] += 64
                if fault == "missing-bridge":
                    r["probes"] = r["probes"][:3]
                if fault == "wide-bridge":
                    r["probes"] = r["probes"][::9]
                if fault in ("missing-bridge", "wide-bridge"):
                    bind_probes(r)
                if fault == "cleanup":
                    r["cleanup"]["verified"] = False
                timing.Timeline(r, *self.samples).device_presentation(6000)


# The synthetic producers only run on the two explicitly named dummy servers.
# Their pulses are generated against JACK presentation time, independently of
# both timing helpers and the downstream matching code.
_PRODUCER = r"""
#include <jack/jack.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
static jack_client_t *client;
static jack_port_t *output[2], *input[2];
static int lanes,device;
static _Atomic unsigned latency;
static volatile sig_atomic_t stop;
static volatile sig_atomic_t added_frames;
static void change_latency(int sig) { added_frames = sig==SIGUSR1 ? 1440 : 0; }
static void propagate_latency(jack_latency_callback_mode_t mode, void *unused) {
    (void)unused;
    if (mode!=JackPlaybackLatency) return;
    for(int i=0;i<lanes;i++) {
        jack_latency_range_t bounds;
        jack_port_get_latency_range(output[i],mode,&bounds);
        bounds.min+=added_frames; bounds.max+=added_frames;
        jack_port_set_latency_range(input[i],mode,&bounds);
    }
}
static void quit(int sig) { (void)sig; stop=1; }
static int process(jack_nframes_t n,void *arg) {
    (void)arg;
    jack_nframes_t f; jack_time_t now,next; float unused;
    if(jack_get_cycle_times(client,&f,&now,&next,&unused)) return 0;
    for(int ch=0;ch<lanes;ch++) {
        float *out=jack_port_get_buffer(output[ch],n);
        for(unsigned i=0;i<n;i++) {
            unsigned t=(now+(uint64_t)((next-now)*(i+atomic_load(&latency))/(double)n))%1000000;
            int shift=device?30000:0;
            out[i]=t>=100000 && t<101000 ? .25f :
                t>=400000+shift && t<401000+shift ? .5f :
                t>=700000+(device?(int)(next-now):0) && t<701000+(device?(int)(next-now):0) ? .75f : 0.f;
        }
    }
    return 0;
}
static int pass_through(jack_nframes_t n,void *unused) {
    (void)unused;
    for(int i=0;i<lanes;i++)
        memcpy(jack_port_get_buffer(output[i],n),jack_port_get_buffer(input[i],n),n*sizeof(float));
    return 0;
}
int main(int argc,char **argv) {
    if(argc!=2) return 2;
    int crone=!strcmp(argv[1],"crone");
    device=strcmp(argv[1],"LinkHut")!=0;
    lanes=device?2:1;
    client=jack_client_open(argv[1],JackNoStartServer|JackUseExactName,NULL);
    if(!client) return 2;
    for(int i=0;i<lanes;i++) {
        char name[30]; snprintf(name,sizeof(name),crone?"output_%d":"out_%d",i+1);
        output[i]=jack_port_register(client,name,JACK_DEFAULT_AUDIO_TYPE,JackPortIsOutput,0);
        if(crone) {
            snprintf(name,sizeof(name),"input_%d",i+5);
            input[i]=jack_port_register(client,name,JACK_DEFAULT_AUDIO_TYPE,JackPortIsInput,0);
        }
    }
    signal(SIGTERM,quit);
    if(!crone) jack_set_process_callback(client,process,NULL);
    else {
        jack_set_process_callback(client,pass_through,NULL);
        jack_set_latency_callback(client,propagate_latency,NULL);
        signal(SIGUSR1,change_latency); signal(SIGUSR2,change_latency);
    }
    int previous=0;
    if(jack_activate(client)) return 2;
    while(!stop) {
        if(crone && added_frames!=previous) {
            previous=added_frames; jack_recompute_total_latencies(client);
        }
        jack_latency_range_t v; jack_port_get_latency_range(output[0],JackPlaybackLatency,&v);
        atomic_store(&latency,v.max); usleep(10000);
    }
    return jack_client_close(client);
}
"""


@unittest.skipUnless(os.getenv("STRATA_TEST_PRIVATE_JACK") == "1", "opt-in two private JACK servers")
class PrivateGraphs(unittest.TestCase):
    def test_two_recorders_measure_aligned_and_thirty_ms_late_pulses(self):
        import wavmeasure
        from concurrent.futures import ThreadPoolExecutor

        root = Path(os.environ.get("STRATA_TEST_STAMP_OUT") or tempfile.mkdtemp(prefix="strata-stamp-test-"))
        root.mkdir(exist_ok=True)
        binary = new_evidence(root / "producer")
        source = new_evidence(root / "producer.c")
        source.write_text(_PRODUCER)
        subprocess.run(["cc", "-std=gnu11", "-O2", str(source), "-ljack", "-o", str(binary)], check=True)
        with ExitStack() as stack:
            log = stack.enter_context(open(new_evidence(root / "jack.log"), "ab"))

            def own(proc):
                def retire():
                    if proc.poll() is None:
                        proc.terminate()
                    proc.wait(timeout=6)

                stack.callback(retire)

            transports = {}
            for side in ("host", "device"):
                name = "stamp-" + side + "-" + uuid.uuid4().hex[:8]
                tr = transports[side] = timing.LocalJack(name)
                own(
                    tr.spawn(
                        ["jackd", "--no-realtime", "--name", name, "-d", "dummy", "-r", "48000", "-p", "256"],
                        stdout=log,
                        stderr=log,
                    )
                )
                for _ in range(80):
                    if (
                        subprocess.run(
                            ["jack_lsp"], env=tr.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
                        ).returncode
                        == 0
                    ):
                        break
                    time.sleep(0.05)
                clients = ["LinkHut"] if side == "host" else ["SuperCollider", "crone"]
                for client in clients:
                    producer = tr.spawn([str(binary), client], stdout=log, stderr=log)
                    own(producer)
                    if client == "crone":
                        crone = producer
                        tr.mixer_pid = producer.pid
                for _ in range(80):
                    ports = tr.run(["jack_lsp"], capture_output=True, text=True).stdout.splitlines()
                    if all(any(p.startswith(c + ":") for p in ports) for c in clients):
                        break
                    time.sleep(0.03)
                if side == "host":
                    tr.run(["jack_connect", "LinkHut:out_1", "system:playback_1"])
                else:
                    for j in (1, 2):
                        tr.run(["jack_connect", "SuperCollider:out_%d" % j, "crone:input_%d" % (4 + j)])
                        tr.run(["jack_connect", "crone:output_%d" % j, "system:playback_%d" % j])
            with timing.TimingPair(
                SimpleNamespace(out=str(root)), "control-" + uuid.uuid4().hex, **transports
            ) as pair:

                def take(side):
                    # jack_rec opens a fixed-name client socket. On one machine,
                    # serialize registration across the two JACK2 servers.
                    if side == "device":
                        time.sleep(0.20)
                    ep = pair.endpoints[side]
                    ports = timing.SOURCES[side] + (timing.presentation.OUTPUT if side == "device" else []) + [ep.name + ":stamp"]
                    return transports[side].run(
                        [
                            "jack_rec",
                            "-b",
                            "16",
                            "-d",
                            "3",
                            "-f",
                            str(new_evidence(root / (side + ".wav"))),
                            *ports,
                        ],
                        stdout=log,
                        stderr=log,
                    )

                with ThreadPoolExecutor(2) as workers:
                    list(workers.map(take, transports))
                receipt = pair.finish()
            host = wavmeasure.read_wav(root / "host.wav")[1]
            device = wavmeasure.read_wav(root / "device.wav")[1]
            t = timing.Timeline(receipt, host[-1], device[-1])

            import copy
            downstream = copy.deepcopy(receipt)
            downstream["endpoints"]["device"]["mixer_after"]["sha256"] = "a" * 64
            engine_only = timing.Timeline(downstream, host[-1], device[-1], retain_engine=True)
            self.assertTrue(all("crone identity changed" in error for error in engine_only.physical_errors))
            self.assertNotIn("device", engine_only.latencies)
            one_lane = copy.deepcopy(receipt)
            ep = one_lane["endpoints"]["device"]
            for graph in [ep["original"], ep["before"], ep["after"], ep["released"],
                          ep["calibration"]["graph"], *ep["graphs"].values()]:
                graph["ports"]["system:playback_1"][0] &= ~4
            one_terminal = timing.Timeline(one_lane, host[-1], device[-1], retain_engine=True)
            self.assertIsNotNone(one_terminal.physical_errors[0])
            self.assertIsNone(one_terminal.physical_errors[1])
            self.assertEqual(one_terminal.latencies["device"][1], t.latencies["device"][1])
            downstream["endpoints"]["device"]["after"]["clients"]["SuperCollider"] = "900000"
            with self.assertRaisesRegex(ValueError, "SuperCollider registration"):
                timing.Timeline(downstream, host[-1], device[-1], retain_engine=True)

            def markers(samples, level):
                return [
                    i
                    for i in range(4800, len(samples) - 4800)
                    if abs(samples[i] - level) < 0.001 and abs(samples[i - 1]) < 0.001
                ]

            for level, delay in ((0.25, 0), (0.5, 30000), (0.75, 256 * 1e6 / 48000)):
                hs = [t.host_presentation(i) for i in markers(host[0], level)]
                ds = [t.device_presentation(i) for i in markers(device[2], level)]
                self.assertGreaterEqual(len(hs), 2)
                self.assertGreaterEqual(len(ds), 2)
                for host_bounds in hs[1:-1] or hs[:1]:
                    d = min(ds, key=lambda p: abs(p[0] - host_bounds[0]))
                    diff = d[0] - host_bounds[1], d[1] - host_bounds[0]
                    self.assertTrue(diff[0] - 50 <= delay <= diff[1] + 50, (diff, delay))
                    if level == 0.5:
                        self.assertGreater(diff[0], 25000)
                    elif level == 0.75:
                        self.assertGreater(diff[0], 0)
                    else:
                        frames = t.device_frame_bounds(host_bounds)
                        self.assertTrue(any(frames[0] <= i <= frames[1] for i in markers(device[2], level)))
            # Change only the propagated latency for part of a second genuine
            # take. The ports remain connected and the original latency returns.
            bad_root = root / "latency-change"
            bad_root.mkdir()
            root = bad_root
            with timing.TimingPair(
                SimpleNamespace(out=str(bad_root)), "latency-excursion", **transports
            ) as pair:

                def watch_excursion():
                    for command in (signal.SIGUSR1, signal.SIGUSR2):
                        time.sleep(0.65)
                        crone.send_signal(command)

                with ThreadPoolExecutor(3) as workers:
                    change = workers.submit(watch_excursion)
                    list(workers.map(take, transports))
                    change.result()
                bad = pair.finish()
            bad_device = wavmeasure.read_wav(root / "device.wav")[1][-1]
            bad_host = wavmeasure.read_wav(root / "host.wav")[1][-1]
            self.assertTrue(
                any(
                    g["ports"]["crone:input_5"][2]
                    == bad["endpoints"]["device"]["before"]["ports"]["crone:input_5"][2] + 1440
                    for g in bad["endpoints"]["device"]["graphs"].values()
                )
            )
            with self.assertRaisesRegex(ValueError, "graph changed"):
                timing.Timeline(bad, bad_host, bad_device)
            root = bad_root.parent
            # Kill just the controller. EOF must retire its two helper children
            # and remove their working directories without a Python finally.
            crashed = root / "crashed"
            crashed.mkdir()
            child_code = (
                "import os,sys; from types import SimpleNamespace; from sliced_link_time import TimingPair,LocalJack; "
                "p=TimingPair(SimpleNamespace(out=sys.argv[1]),'interrupted',host=LocalJack(sys.argv[2]),"
                "device=LocalJack(sys.argv[3], mixer_pid=int(sys.argv[4]))); p.__enter__(); os._exit(19)"
            )
            child = subprocess.run(
                [
                    sys.executable,
                    "-c",
                    child_code,
                    str(crashed),
                    *(tr.env["JACK_DEFAULT_SERVER"] for tr in transports.values()),
                    str(crone.pid),
                ],
                env=dict(os.environ, PYTHONPATH=str(Path(__file__).parent)),
                timeout=35,
            )
            self.assertEqual(child.returncode, 19)
            prior = next(crashed.glob("sliced-link-timing/*/receipt.json"))
            lost = json.loads(prior.read_text())
            dirs = [Path(e["directory"]) for e in lost["endpoints"].values()]
            for _ in range(100):
                if not any(path.exists() for path in dirs):
                    break
                time.sleep(0.05)
            self.assertFalse(any(path.exists() for path in dirs))
            owner = timing.TimingPair(SimpleNamespace(out=str(crashed)), "subsequent", **transports)
            # Simulate interruption after keep_earlier archived a previous
            # receipt and before the freshly written receipt was renamed.
            new_evidence(prior)
            self.assertFalse(prior.exists())
            owner.recover(prior)
            self.assertTrue(json.loads(prior.read_text())["cleanup"]["verified"])
            # A helper disappearing during acquisition must preserve the partial
            # evidence, retire its counterpart, and never yield a valid timeline.
            victim = timing.TimingPair(SimpleNamespace(out=str(crashed)), "mid-capture-loss", **transports)
            with self.assertRaises((ValueError, OSError)):
                with victim:
                    ep = victim.endpoints["device"]
                    pid = ep.record["pid"]
                    self.assertEqual(os.readlink("/proc/%d/exe" % pid), ep.directory + "/stamp")
                    os.kill(pid, signal.SIGTERM)
                    ep.process.wait(timeout=6)
                    victim.finish()
            loss = json.loads((victim.folder / "receipt.json").read_text())
            self.assertTrue(loss["error"])
            self.assertTrue(loss["cleanup"]["verified"])
            self.assertTrue((victim.folder / "bridge.jsonl").stat().st_size)


if __name__ == "__main__":
    unittest.main()
