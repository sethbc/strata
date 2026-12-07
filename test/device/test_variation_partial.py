"""The public variation collector and replay with local recorder and file-transfer boundaries."""
from array import array
from contextlib import ExitStack
import hashlib
import math
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest.mock import Mock, patch

import judge
import norns
import rejudge
import rig as rigmod
import section4
from test_rig_safety import inside_window
import wavmeasure


class VariationPartial(unittest.TestCase):
    def setUp(self):
        inside_window(self)
        self.stack = ExitStack()
        self.addCleanup(self.stack.close)
        self.root = Path(self.stack.enter_context(tempfile.TemporaryDirectory()))
        self.rig = rigmod.Rig("offline", str(self.root))
        self.sent = OSError("next transfer interrupted")
        self.broken = False
        self.stop = None
        for fn in ("load", "voice_plain", "sets"):
            self.stack.enter_context(patch.object(section4, fn))
        self.stack.enter_context(patch.object(section4, "begin", return_value={"prepared": True}))
        self.end = self.stack.enter_context(patch.object(section4, "end"))
        self.stack.enter_context(patch.object(section4.time, "sleep"))
        self.stack.enter_context(patch.object(self.rig, "listen"))
        self.stack.enter_context(patch.object(self.rig, "report"))
        self.quiet = self.stack.enter_context(patch.object(self.rig, "quiet", return_value=([], [])))
        self.stack.enter_context(patch.object(section4, "signals", return_value={
            "chirps": "up", "chirps-rev": "down", "c4": "c4"}))
        self.stack.enter_context(patch.object(self.rig, "record_start", lambda seconds, name, ports=None: {"name": name, "seconds": seconds}))
        self.stack.enter_context(patch.object(self.rig, "record_finish", lambda h, section, keep, analyze=True:
            self.record(h["seconds"], h["name"], section, keep)))
        self.stack.enter_context(patch.object(self.rig.device, "fetch", self.fetch))
        self.rate = 8000
        for kind in ("up", "down", "c", "jitter", "on", "off"):
            phase, signal = 0., array("f")
            seconds = 5.5 if kind in ("up", "down") else 7.5
            for frame in range(int(seconds * self.rate)):
                t = frame / self.rate
                freq = {"up": 800+900*(t%1), "down": 1900-900*(t%1), "c": 261.63,
                        "jitter": (277.18, 554.36)[int(2*t)%2],
                        "on": 261.63, "off": 277.18}[kind]
                phase += 2*math.pi*freq/self.rate
                sounding = kind not in ("on","off") or t%0.5 < 0.17
                signal.append(0.35*math.sin(phase) if sounding else 0.)
            path = rigmod.new_evidence(self.root / (kind + ".wav"))
            wavmeasure.write_wav(path, self.rate, [signal, signal])

    def fetch(self, remote, local):
        if remote == self.stop:
            raise self.sent
        shutil.copyfile(self.root/(remote+".wav"), local)

    def record(self, seconds, name, section, keep):
        if self.stop and name.startswith(self.stop):
            raise self.sent
        sources = {"reverse-0": "down" if self.broken else "up", "reverse-100": "down",
                   "reverse-reference": "down", "quantize-on": "on", "quantize-off": "off",
                   "jitter-0": "c", "jitter-12": "jitter", "jitter-on": "c"}
        source = next(s for prefix, s in sources.items() if name.startswith(prefix))
        path = self.rig.evidence_path(section, name+".wav")
        shutil.copyfile(self.root/(source+".wav"), path)
        return path, {}

    def judged(self, wanted):
        before = self.rig.read_json("verdicts.json", {})["4.3"]
        self.assertEqual(before["verdict"], wanted, before)
        self.assertEqual(rejudge.rejudge(self.rig, ["4.3"]), ["4.3"])
        self.assertEqual(self.rig.read_json("verdicts.json", {})["4.3"]["verdict"], wanted)
        return self.rig.read_json("4/variation.json", {})

    def interrupt(self, arm, expectation):
        self.stop = arm
        with self.assertRaises(OSError) as raised:
            section4.variation(self.rig)
        self.assertIs(raised.exception, self.sent)
        return self.judged(expectation)

    def test_measured_direction_supersedes_prior_pass_and_survives_later_complete_run(self):
        self.assertEqual(section4.variation(self.rig), 0)
        first = self.judged(judge.PASSED)
        self.rig.verdict("4.1", judge.FAILED, "independent hold failure")
        self.broken = True
        partial = self.interrupt("reverse-100", judge.FAILED)
        self.assertLess(partial["rising"]["0"], judge.RISING_FORWARD)
        self.assertNotIn("100", partial["rising"])
        self.assertIn(str(self.sent), partial["acquisition_error"])
        self.assertNotEqual(first["capture"], partial["capture"])
        receipt = partial["recordings"]["reverse-0"]
        path = self.root/receipt["path"]
        self.assertEqual(hashlib.sha256(path.read_bytes()).hexdigest(), receipt["sha256"])
        self.assertEqual(path.read_bytes(), (self.root/"down.wav").read_bytes())
        self.broken, self.stop = False, None
        self.assertEqual(section4.variation(self.rig), 0)
        last = self.judged(judge.PASSED)
        self.assertNotEqual(last["capture"], partial["capture"])
        self.assertEqual(hashlib.sha256(path.read_bytes()).hexdigest(), receipt["sha256"])
        self.assertEqual(self.rig.read_json("verdicts.json", {})["4.1"]["verdict"], judge.FAILED)
        self.assertEqual(self.quiet.call_count, 3)
        self.assertEqual(self.end.call_count, 3)

    def test_early_reference_and_quantize_take_survive_next_transfer_error(self):
        partial = self.interrupt("down", judge.NOT_YET)
        self.assertGreater(partial["references"]["straight_file"], .6)
        self.assertNotIn("reversed_file", partial["references"])
        self.assertIn("reference-chirps", partial["recordings"])
        partial = self.interrupt("quantize-on-2", judge.NOT_YET)
        self.assertEqual(len(partial["quantize"]["on"]["by_take"]), 1)
        self.assertGreater(len(partial["grain_hz"]["on"]), 0)

    def test_reference_received_before_transfer_error_is_identified_but_unscored(self):
        def receive_then_fail(remote, local):
            shutil.copyfile(self.root / (remote + ".wav"), local)
            raise self.sent
        with patch.object(self.rig.device, "fetch", receive_then_fail):
            partial = self.interrupt("reference", judge.NOT_YET)
        self.assertNotIn("straight_file", partial["references"])
        receipt = partial["recordings"]["reference-chirps"]
        self.assertEqual(hashlib.sha256((self.root / "up.wav").read_bytes()).hexdigest(), receipt["sha256"])

    def test_short_acknowledged_reference_leaves_the_four_second_reading_unset(self):
        short = rigmod.new_evidence(self.root / "one-second.wav")
        wavmeasure.write_wav(short, self.rate, [[0.] * self.rate] * 2)

        def fetch_reference(remote, local):
            if remote == "up":
                shutil.copyfile(short, local)
            else:
                raise self.sent

        with patch.object(self.rig.device, "fetch", fetch_reference):
            with self.assertRaisesRegex(norns.RigError, "reference audio"):
                section4.variation(self.rig)
        partial = self.judged(judge.NOT_YET)
        self.assertNotIn("straight_file", partial["references"])
        receipt = partial["recordings"]["reference-chirps"]
        self.assertEqual(receipt["sha256"], hashlib.sha256(short.read_bytes()).hexdigest())

    def test_truncated_file_after_lost_reference_reply_has_no_receipt(self):
        def receive_prefix(remote, local):
            target = rigmod.new_evidence(Path(local))
            target.write_bytes((self.root / "up.wav").read_bytes()[:52])
            raise self.sent

        out = {"capture": "this-capture", "recordings": {}}
        with patch.object(self.rig.device, "fetch", receive_prefix), self.assertRaises(OSError) as raised:
            section4.file_rising(self.rig, "up", "chirps", out)
        self.assertIs(raised.exception, self.sent)
        self.assertEqual(out["recordings"], {})

    def test_lost_reference_reply_rejects_a_link_to_unrelated_audio(self):
        def link_then_fail(remote, local):
            Path(local).symlink_to(self.root / "up.wav")
            raise self.sent

        out = {"capture": "this-capture", "recordings": {}}
        with patch.object(self.rig.device, "fetch", link_then_fail), self.assertRaises(OSError) as raised:
            section4.file_rising(self.rig, "up", "chirps", out)
        self.assertIs(raised.exception, self.sent)
        self.assertEqual(out["recordings"], {})

    def test_current_take_scores_complete_descending_audio_before_lost_fetch_reply(self):
        def publish_then_fail(remote, local):
            shutil.copyfile(self.root / "down.wav", local)
            raise self.sent

        def start(seconds, name):
            return {"name": name, "seconds": seconds, "channels": 2,
                    "remote": "/offline/current.wav", "process": Mock()}

        with patch.object(self.rig, "record_start", start), patch.object(
                self.rig, "record_finish", rigmod.Rig.record_finish.__get__(self.rig)), patch.object(
                self.rig.device, "fetch", publish_then_fail):
            partial = self.interrupt("unused", judge.FAILED)
        self.assertLess(partial["rising"]["0"], .1)
        receipt = partial["recordings"]["reverse-0"]
        self.assertEqual((self.root / receipt["path"]).read_bytes(), (self.root / "down.wav").read_bytes())

    def test_partial_failure_keeps_original_exception_and_both_cleanup_errors(self):
        self.broken = True
        self.end.side_effect = ValueError("restore missing")
        self.quiet.side_effect = RuntimeError("console missing")
        row = self.interrupt("reverse-100", judge.FAILED)
        self.assertEqual((row["restore_error"], row["console_error"]), ("restore missing","console missing"))

    def test_unread_siblings_cannot_hide_a_measured_failure(self):
        for partial in ({"rising":{"100":.8}}, {"spread":{"0":1.5}}, {"spread":{"12":0}},
                        {"references":{"straight_file":0}}, {"references":{"reversed_through":.99}},
                        {"quantize":{"on":{"by_take":[{"grains":40,"in_key":0},None]}}},
                        {"rising":{"0":float("nan")}, "in_scale":{"off":1}}):
            with self.subTest(partial=partial):
                self.assertEqual(judge.variation(partial)[0], judge.FAILED)
        for partial in ({}, {"references":{"straight_file":.95}}, {"quantize":{"on":{"by_take":[{}]}}},
                        {"rising":None,"spread":{"12":float("nan")}}, {"quantize":{"on":{"grains":-1}}}):
            with self.subTest(partial=partial):
                self.assertEqual(judge.variation(partial)[0], judge.NOT_YET)
