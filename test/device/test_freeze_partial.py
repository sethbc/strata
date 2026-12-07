"""Public capture and replay of interrupted freeze holds (#1727)."""
from contextlib import nullcontext
import hashlib
import math
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import judge
import rejudge
import rig as rig_module
import section4
from test_rig_safety import inside_window
import wavmeasure


class FreezePartial(unittest.TestCase):
    def setUp(self):
        inside_window(self)

    def test_interrupted_retune_replaces_previous_pass_and_keeps_its_pcm(self):
        with tempfile.TemporaryDirectory() as folder:
            rig = rig_module.Rig("offline", folder, results_path=str(Path(folder) / "RESULTS.md"))
            rate = 12000
            quiet = Mock()
            restore = Mock()
            failure = OSError("second recorder transfer unavailable")
            control_hz = 220
            interrupt = True

            def finish(handle, section, keep):
                seconds, name = handle["seconds"], handle["name"]
                if interrupt and not name.startswith("freeze-synth-control"):
                    raise failure
                tone = 220
                if name.startswith("freeze-synth-control"):
                    tone = control_hz
                audio = [0.35 * math.sin(2 * math.pi * tone * n / rate) for n in range(int(seconds * rate))]
                if name.startswith("freeze-buffer-control"):
                    for n in range(int(2.5 * rate), len(audio)):
                        audio[n] = 0.35 * math.sin(2 * math.pi * 440 * n / rate)
                path = rig.evidence_path(section, name + ".wav")
                wavmeasure.write_wav(path, rate, [audio, audio])
                return path, {"channels": [{"clicks": []}, {"clicks": []}]}

            def close(out, *, preserve_faults):
                from tests import observed_consoles
                self.assertTrue(preserve_faults)
                out["console_coverage"] = observed_consoles()
                return [], []
            quiet.side_effect = close

            def replay(expected):
                self.assertEqual(rig.read_json("verdicts.json", {})["4.1"]["verdict"], expected)
                rejudge.rejudge(rig, ["4.1"])
                row = rig.read_json("verdicts.json", {})["4.1"]
                self.assertEqual(row["verdict"], expected, row["what"])
                return row["what"]

            with patch.multiple(section4, signals=lambda _: {"sweep": "test.wav"}, begin=lambda *_: {},
                                end=restore, load=Mock(return_value=16), sets=Mock(), voice_plain=Mock()), \
                    patch.object(section4.time, "sleep"), patch.object(rig.device, "lua_value", return_value="standard"), \
                    patch.multiple(rig, listen=Mock(), quiet=quiet, record_finish=finish, report=Mock(),
                                   record_start=lambda seconds, name: {"seconds": seconds, "name": name}):
                from tests import Section4
                prior = Section4().freeze(tier="standard", spectral=None)
                ref = "4/freeze-hold.json"
                rig.save_json("4", "freeze-hold", prior)
                rig.verdict("4.1", *judge.freeze_hold(prior), evidence=ref)
                for hz, verdict in ((220, judge.FAILED), (330, judge.NOT_YET)):
                    control_hz = hz
                    restore.side_effect = RuntimeError("put-back interrupted") if hz == 220 else None
                    with self.assertRaises(OSError) as raised:
                        section4.freeze_hold(rig)
                    self.assertIs(raised.exception, failure)
                    what = replay(verdict)
                    self.assertIn("second recorder transfer unavailable", what)
                    if verdict == judge.FAILED:
                        self.assertIn("unfrozen control did not follow", what)
                        self.assertIn("put-back interrupted", what)
                    out = rig.read_json(ref, {})
                    entry = out["recordings"]["freeze-synth-control"]
                    pcm = Path(folder, entry["path"])
                    self.assertEqual(hashlib.sha256(pcm.read_bytes()).hexdigest(), entry["sha256"])
                    if hz == 220:
                        fault_pcm = pcm
                    else:
                        self.assertNotEqual(fault_pcm, pcm)
                self.assertEqual(quiet.call_count, 2)
                interrupt = False
                section4.freeze_hold(rig)
                replay(judge.PASSED)
                self.assertTrue(fault_pcm.exists())

    def test_independent_buffer_and_spectral_readings_survive_missing_partners(self):
        out = {"f1": 220, "f2": 330, "tier": "high", "synth": {},
               "buffer": {"control_ratio": 1, "control_fft_db": [-30] * 4},
               "spectral": {"only_spectral": {"spectral_ratio": 2}, "mode": "spectral",
                            "trials": [{"fft_window_db": [-30] * 4}]}}
        verdict, reading = judge.freeze_hold(out)
        self.assertEqual(verdict, judge.FAILED, reading)
        self.assertIn("unfrozen buffer voice did not move", reading)
        self.assertIn("spectral freeze did not hold", reading)
        self.assertIn("synth", reading)

    def test_spectral_buzz_proof_exception_keeps_pcm_and_first_error(self):
        with tempfile.TemporaryDirectory() as folder:
            rig = rig_module.Rig("offline", folder, results_path=str(Path(folder) / "RESULTS.md"))
            name = "freeze-spectral-buzz-proof"
            for failed_injection, frames in ((True, 72000), (False, 72000), (False, 20)):
                with self.subTest(injection=failed_injection, frames=frames):
                    out = {"capture": "%s-%d" % (failed_injection, frames), "recordings": {}}
                    injection = RuntimeError("buzz command interrupted")
                    transfer = OSError("after successful fetch")
                    def finish(handle, section, keep):
                        path = rig.evidence_path(section, name + "-" + out["capture"] + ".wav")
                        wavmeasure.write_wav(path, 12000, [[0.] * frames] * 2)
                        handle["fetched_wav" if frames == 72000 else "unqualified_wav"] = str(path)
                        raise transfer
                    scans = dict(measured_take=lambda *args, **kwargs: nullcontext((12000, [[0.]], {"channels": [{"clicks": []}]})),
                                 sets=Mock(), sweep_then_freeze=Mock(return_value="spectral"),
                                 window_dominants=Mock(return_value=([440.] * 4, [-30.] * 4)),
                                 buzz=Mock(return_value=[-30., 20.]), line=Mock(return_value=[5., 20.]))
                    with patch.multiple(section4, **scans), patch.object(wavmeasure, "spectral_drift", return_value={"max_band_db": 1}), \
                            patch.object(section4.time, "sleep"), patch.object(rig, "record_start", return_value={}), \
                            patch.object(rig, "record_finish", side_effect=finish) as finished, \
                            patch.object(rig.device, "sc", side_effect=injection if failed_injection else None):
                        with self.assertRaises((RuntimeError, OSError)) as caught:
                            section4.spectral_sweeps(rig, out)
                    self.assertIs(caught.exception, injection if failed_injection else transfer)
                    if failed_injection:
                        self.assertIs(caught.exception.__cause__, transfer)
                    finished.assert_called_once()
                    self.assertIs(finished.call_args.args[0].get("complete_take"), True)
                    if not failed_injection and frames == 72000:
                        self.assertEqual(out["spectral"]["line_proof"], [5., 20.])
                        self.assertIn("calibration peak missed", judge.freeze_hold(out)[1])
                    else:
                        self.assertNotIn("line_proof", out["spectral"])
                    receipt = out["recordings" if frames == 72000 else "incomplete_recordings"][name]
                    self.assertEqual(receipt["sha256"], hashlib.sha256(Path(folder, receipt["path"]).read_bytes()).hexdigest())

    def test_malformed_archive_fields_leave_independent_evidence_judged(self):
        from tests import Section4
        seed = Section4().freeze(tier="standard", spectral=None)
        bad = {"control": {"f1_db": -20, "f2_db": -75}}
        cases = [
            ({"synth": dict(bad, frozen=[-20, -70])}, judge.FAILED, "unfrozen control did not follow"),
            ({"synth": bad, "buffer": {"frozen_ratio": "unread"}}, judge.FAILED, "unfrozen control did not follow"),
            ({"synth": dict(seed["synth"], clicks=1), "spectral": {"only_spectral": {}, "trials": [None]}},
             judge.FAILED, "clicks in the holds"),
            ({"synth": dict(seed["synth"], control={"f1_db": True, "f2_db": False})}, judge.NOT_YET, "synth control"),
            ({"synth": dict(seed["synth"], control={"f1_db": float("nan"), "f2_db": 5})}, judge.NOT_YET, "synth control"),
            ({"f1": None, "f2": None}, judge.NOT_YET, "frequencies"),
        ]
        with tempfile.TemporaryDirectory() as folder:
            rig = rig_module.Rig("offline", folder, results_path=str(Path(folder) / "RESULTS.md"))
            for update, expected, wanted in cases:
                with self.subTest(update=update):
                    out = dict(seed, **update)
                    rig.save_json("4", "freeze-hold", out)
                    rig.verdict("4.1", *judge.freeze_hold(out), evidence="4/freeze-hold.json")
                    rejudge.rejudge(rig, ["4.1"])
                    row = rig.read_json("verdicts.json", {})["4.1"]
                    self.assertEqual(row["verdict"], expected, row["what"])
                    self.assertIn(wanted, row["what"])

    def test_bad_retune_in_the_take_that_loses_its_cleanup_ack(self):
        with tempfile.TemporaryDirectory() as folder:
            rig = rig_module.Rig("offline", folder, results_path=str(Path(folder) / "RESULTS.md"))
            failure = OSError("cleanup reply lost after fetch")
            rate = 12000
            signal = [0.35 * math.sin(2 * math.pi * 220 * n / rate) for n in range(int(4.5 * rate))]

            def finish(handle, section, keep):
                path = rig.evidence_path(section, handle["name"] + ".wav")
                wavmeasure.write_wav(path, rate, [signal, signal])
                handle["fetched_wav"] = path
                raise failure

            with patch.multiple(section4, signals=lambda _: {"sweep": "test.wav"}, begin=lambda *_: {}, end=Mock(),
                                sets=Mock(), voice_plain=Mock()), patch.object(section4.time, "sleep"), \
                    patch.object(rig.device, "lua_value", return_value="standard"), \
                    patch.multiple(rig, listen=Mock(), quiet=Mock(return_value=([], [])), report=Mock(),
                                   record_start=lambda seconds, name: {"name": name}, record_finish=finish):
                with self.assertRaises(OSError) as raised:
                    section4.freeze_hold(rig)
            self.assertIs(raised.exception, failure)
            out = rig.read_json("4/freeze-hold.json", {})
            self.assertIn("freeze-synth-control", out["recordings"])
            self.assertEqual(rig.read_json("verdicts.json", {})["4.1"]["verdict"], judge.FAILED)
            rejudge.rejudge(rig, ["4.1"])
            row = rig.read_json("verdicts.json", {})["4.1"]
            self.assertEqual(row["verdict"], judge.FAILED)
            self.assertIn("unfrozen control did not follow", row["what"])
            self.assertIn(str(failure), row["what"])
