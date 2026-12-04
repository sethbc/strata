"""Native, offline calibration of the production sliced-loop path (issue #1708)."""
from contextlib import nullcontext
import copy
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import sliced_link_render as render

HERE = Path(__file__).resolve().parent
SOURCE = os.environ.get("STRATA_SLICE_SOURCE")
TRACES = os.environ.get("STRATA_SLICE_TRACES")


class TraceReceipts(unittest.TestCase):
    def test_real_dispatch_and_beat_receipts_must_cover_the_whole_grid(self):
        grid = list(range(0, 384000, 12000))
        trace = {"mode": "stretch", "bpm": 120, "sample_rate": 48000, "expected_hit_frames": grid,
                 "launch_beat": 12, "observed": [], "settings": {"slot": 8, "voice": 1, "root": 60, "pool": 4,
                     "controls": {"v1_note_cap": 8}, "frames": 96000, "markers": list(range(0, 96000, 12000)),
                     "routes": [dict.fromkeys(range(7), False)] * 7}, "events": [
                         {"frame": -1000, "command": "loadBuffer", "args": [7, "source.wav", 0]}]}
        for i, frame in enumerate(grid):
            number = i % 8 + 1
            trace["observed"].append({"beat": 12 + i / 2, "voice": 1, "slot": 1, "pitch": 60,
                                      "slice": number, "step": number, "hit": 1, "region": [(number-1)/8, .125]})
            for name, args in (("setGrainParam", [0, "regionStart", (number-1)/8]),
                               ("setGrainParam", [0, "regionLength", .125]),
                               ("voiceOn", [0, 100, .5, 0, .02, 100, 1]) if i == 0 else ("retrigger", [0, .8])):
                trace["events"].append({"frame": frame, "command": name, "args": args})
        self.assertEqual(len(render.calibration(trace, "stretch", 120)[1]), 32)
        for fault in ("missing", "extra", "beat", "slot", "voice", "shifted"):
            altered = copy.deepcopy(trace)
            if fault == "missing":
                altered["events"].pop()
            elif fault == "extra":
                altered["events"].append({"frame": grid[-1]+6000, "command": "retrigger", "args": [0,.8]})
            elif fault == "shifted":
                for receipt in altered["observed"]:
                    receipt["beat"] += 4
            else:
                altered["observed"][-1][fault] = 2
            with self.subTest(fault=fault), self.assertRaises(ValueError):
                render.calibration(altered, "stretch", 120)

    def test_native_routing_requires_filter_master_and_actual_other_path(self):
        graph = {"strataVoiceMix": {"out": 24, "otherIn": 54}, "strataFilter": {"in": 24, "out": 26},
                 "strataMaster": {"in": 26, "out": 6}}
        self.assertIsNone(render.check_routing(graph, [54]))
        for kind in ("strataFilter", "strataMaster"):
            with self.subTest(kind=kind), self.assertRaises(ValueError):
                render.check_routing({k: v for k, v in graph.items() if k != kind}, [54])
        with self.assertRaisesRegex(ValueError, "routing"):
            render.check_routing(graph, [0])

    def test_input_snapshot_survives_changes_to_the_callers_files(self):
        with tempfile.TemporaryDirectory() as temp:
            folder = Path(temp)
            source = render.new_evidence(folder / "original.wav")
            source.write_bytes(b"ab")
            traces = folder / "traces"
            traces.mkdir()
            for mode, bpm in render.ARMS:
                path = render.new_evidence(traces / f"{mode}-{bpm}.json")
                path.write_bytes(b'{"original": true}')
            native = folder / "native"
            native.mkdir()
            stored, snapshots = render.snapshot_inputs(source, traces, native, render.digest(source))
            source.write_bytes(b"cd")
            path.write_bytes(b"{}")
            self.assertEqual(stored.read_bytes(), b"ab")
            self.assertEqual({p.read_bytes() for p in snapshots.values()}, {b'{"original": true}'})

    def test_score_accepts_only_fixture_commands(self):
        with tempfile.TemporaryDirectory() as temp:
            with self.assertRaisesRegex(ValueError, "fixture command"):
                render.write_trace(Path(temp) / "bad.tsv", [(100, "clearBuffer", 3)])

    def test_readback_requires_the_hit_region_and_native_pitch_controls(self):
        required = render.grain_pins("repitch", 90, None)
        hit = {"frame": 192000, "start": .5, "length": .125, "slot": 1, "slice": 5}
        controls = dict(required, regionStart=.5, regionLength=.125)
        self.assertIsNone(render.check_grain(controls, hit, required))
        for key, value in (("regionStart", 0), ("followRate", 1), ("grainDensity", 10)):
            with self.subTest(key=key), self.assertRaisesRegex(ValueError, key):
                render.check_grain(dict(controls, **{key: value}), hit, required)


@unittest.skipUnless(SOURCE and TRACES, "supply the immutable section 12.2 source for the native render")
class SlicedRender(unittest.TestCase):
    def test_registered_engine_drives_the_scored_regions(self):
        import wavmeasure
        retained = os.environ.get("STRATA_SLICE_OUTPUT")
        destination = nullcontext(retained) if retained else tempfile.TemporaryDirectory()
        with destination as temp:
            folder = Path(temp)
            subprocess.run([sys.executable, HERE / "sliced_link_render.py", SOURCE, folder, "--traces", TRACES], check=True)
            report = json.loads((folder / "render.json").read_text())
            for name in ("stretch-90", "stretch-120", "stretch-160", "repitch-90"):
                arm = report["arms"][name]
                self.assertEqual([hit["slice"] for hit in arm["events"]], list(range(1, 9)) * 4)
                self.assertEqual(arm["events"][0]["frame"], arm["downbeat_frame"])
                self.assertIn(0, {hit["slot"] for hit in arm["events"]})
                self.assertTrue(any(hit["slot"] > 0 for hit in arm["events"]))
                rate, channels = wavmeasure.read_wav(folder / (name + ".wav"))
                self.assertEqual(rate, 48000)
                self.assertEqual(len(channels), 2)
                for channel in channels:
                    self.assertLess(max(map(abs, channel[:arm["downbeat_frame"]])), 1e-5)
                    self.assertGreater(max(map(abs, channel)), .01)
            arms = report["arms"]
            reference = arms["stretch-120"]
            target = reference["expected_hit_frames"][20]
            rate, clean = wavmeasure.read_wav(folder / "stretch-120.wav")
            for fault in ("missing", "reattack", "wrong-id", "short-tail"):
                name = "stretch-120-" + fault
                with self.subTest(fault=fault):
                    arm = arms[name]
                    self.assertEqual(arm["expected_hit_frames"], reference["expected_hit_frames"])
                    _, changed = wavmeasure.read_wav(folder / (name + ".wav"))
                    for normal, altered in zip(clean, changed):
                        self.assertEqual(normal[:target], altered[:target])
                        self.assertNotEqual(normal[target:target + rate], altered[target:target + rate])
            delayed = arms["stretch-120-bar-late"]
            self.assertEqual(delayed["downbeat_frame"], reference["downbeat_frame"])
            self.assertEqual(delayed["events"][0]["frame"] - delayed["downbeat_frame"], rate * 2)
            self.assertEqual(arms["repitch-90-wrong-repitch"]["wav_sha256"], arms["stretch-90"]["wav_sha256"])
            self.assertNotEqual(arms["repitch-90"]["wav_sha256"], arms["stretch-90"]["wav_sha256"])


if __name__ == "__main__":
    unittest.main()
