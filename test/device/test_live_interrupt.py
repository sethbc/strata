"""The real live recorder lifecycle with local stand-ins for SSH, jack_rec and rsync."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch
import wave

import norns
import rig as rigmod
import section16


class LiveInterrupt(unittest.TestCase):
    def setUp(self):
        root = Path(self.enter(tempfile.TemporaryDirectory()))
        self.remote, self.out = root / "device", root / "archive"
        self.remote.mkdir()
        with wave.open(str(self.remote / "source.wav"), "wb") as wav:
            wav.setparams((2, 2, 8000, 0, "NONE", "not compressed"))
            signal = bytearray(b"\x20\x00\x40\x00" * 1024)
            signal[800:802] = b"\x00\x40"  # a click on the left only
            wav.writeframes(signal)
        self.raw = (self.remote / "source.wav").read_bytes()
        jack = rigmod.new_evidence(self.remote / "jack_rec")
        jack.write_text('#!/bin/sh\ncp source.wav "$2"\n')
        jack.chmod(0o755)
        self.rig = rigmod.Rig("offline", str(self.out), results_path=str(root / "results.md"))
        self.sent, self.muted, self.reaped = KeyboardInterrupt("release interrupted"), False, []
        popen = subprocess.Popen
        def launch(command, **kwargs):
            proc = popen(["sh", "-c", command[-1]], cwd=self.remote,
                         env=dict(os.environ, PATH=str(self.remote) + ":" + os.environ["PATH"]), **kwargs)
            self.recorder_group = os.getpgid(proc.pid)
            wait = proc.wait
            def reap(**options):
                self.reaped.append(self.muted)
                try:
                    return wait(**options)
                finally:
                    proc.stdout.close()
            proc.wait = reap
            return proc
        self.enter(patch.object(rigmod.subprocess, "Popen", launch))
        self.fetch_error = False
        self.fetches = []
        def fetch(remote, local):
            self.fetches.append(remote)
            if self.fetch_error:
                raise norns.RigError("rsync unavailable")
            shutil.copyfile(self.remote / remote, local)
        self.enter(patch.object(self.rig.device, "fetch", fetch))
        def remove(command):
            target = command.removeprefix("rm -f -- ")
            self.assertNotEqual(target, command)
            (self.remote / target).unlink(missing_ok=True)
        self.enter(patch.object(self.rig.device, "ssh", remove))
        def report(code, *unused):
            self.muted = 'rig.stop_all(); params:set("reverb_freeze", 0)' in code
        self.enter(patch.object(self.rig, "report", report))
        self.enter(patch.object(section16.time, "sleep"))
        self.enter(patch.object(section16, "live_setup", return_value={}))
        self.enter(patch.object(section16, "read_stage", side_effect=lambda r, k, v: v))
        self.interrupt = True
        def event(r, out, name, *args):
            if self.interrupt and name == "release":
                raise self.sent
        self.enter(patch.object(section16, "live_event", event))

    def enter(self, context):
        value = context.__enter__()
        self.addCleanup(context.__exit__, None, None, None)
        return value

    def arm(self):
        return section16.released_live(self.rig, "rf-live-s0")

    def interrupted(self):
        with self.assertRaises(KeyboardInterrupt) as raised:
            self.arm()
        self.assertIs(raised.exception, self.sent)
        self.assertEqual(self.reaped, [True], "reset the audio before waiting on the owned process")
        receipts = list((self.out / "16").glob("*-recovery.json"))
        self.assertEqual(len(receipts), 1)
        receipt = json.loads(receipts[0].read_text())
        self.assertEqual(receipt["trial"], "rf-live-s0")
        self.assertEqual(receipt["status"], "interrupted")
        return receipt

    def public_case(self):
        self.enter(patch.multiple(section16, begin=Mock(return_value={}), end=Mock(),
                                  unfrozen_tail=Mock(return_value=[{}, {}]), frozen_hold=Mock(return_value=[{}, {}])))
        self.enter(patch.object(self.rig, "listen"))
        self.enter(patch.object(self.rig, "quiet", return_value=([], [])))

    def test_public_result_write_failure_does_not_replace_the_operator_interrupt(self):
        self.public_case()
        save = self.rig.save_json
        def fail(section, name, payload, **kwargs):
            if name == "reverb-hold":
                raise OSError("result file unavailable")
            return save(section, name, payload, **kwargs)
        with patch.object(self.rig, "save_json", side_effect=fail), self.assertRaises(KeyboardInterrupt) as caught:
            section16.reverb_hold(self.rig)
        self.assertIs(caught.exception, self.sent)
        receipt = json.loads(next((self.out / "16").glob("*-recovery.json")).read_text())
        self.assertEqual((self.out / receipt["wav"]).read_bytes(), self.raw)

    def test_public_interruption_keeps_owned_wav_and_propagates_while_the_verdict_is_incomplete(self):
        self.public_case()
        with patch.object(self, "arm", lambda: section16.reverb_hold(self.rig)):
            receipt = self.interrupted()
        self.assertEqual((self.out / receipt["wav"]).read_bytes(), self.raw)
        self.assertFalse((self.remote / receipt["remote"]).exists())
        self.assertEqual(self.rig.read_json("verdicts.json", {})["16.1"]["verdict"], "NOT YET")
        self.interrupt = False
        with patch.dict(os.environ, RIG_KEEP_WAVS="1"):
            rows = self.arm()
        self.assertNotEqual(rows[0]["recording"], receipt["recording"])
        self.assertEqual((self.out / receipt["wav"]).read_bytes(), self.raw)
        self.assertEqual((self.out / "16" / (rows[0]["recording"] + ".wav")).read_bytes(), self.raw)

    def test_failed_interrupted_fetch_survives_same_name_retry_and_clean_capture_removes_its_own_raw(self):
        self.fetch_error = True
        receipt = self.interrupted()
        self.assertIn("rsync unavailable", receipt["error"])
        self.assertIsNone(receipt["wav"])
        original = self.remote / receipt["remote"]
        self.assertEqual(original.read_bytes(), self.raw)
        self.fetch_error, self.interrupt = False, False
        with patch.dict(os.environ, RIG_KEEP_WAVS=""):
            rows = self.arm()
        self.assertNotEqual(self.fetches[0], self.fetches[1])
        self.assertEqual(original.read_bytes(), self.raw)
        self.assertFalse((self.remote / self.fetches[1]).exists())
        self.assertEqual(list((self.out / "16").glob("*.wav")), [])
        self.assertTrue((self.out / "16" / (rows[0]["recording"] + ".json")).is_file())

    def test_terminal_interrupt_cannot_kill_the_wait_for_the_remote_recorder(self):
        receipt = self.interrupted()
        self.assertNotEqual(self.recorder_group, os.getpgrp())
        self.assertEqual((self.out / receipt["wav"]).read_bytes(), self.raw)

    def test_caught_terminal_hangup_finalizes_the_same_owned_recording(self):
        self.sent = SystemExit(129)  # Rig's SIGHUP handler
        with self.assertRaises(SystemExit) as caught:
            self.arm()
        self.assertIs(caught.exception, self.sent)
        self.assertEqual(self.reaped, [True])
        receipt = json.loads(next((self.out / "16").glob("*-recovery.json")).read_text())
        self.assertEqual((self.out / receipt["wav"]).read_bytes(), self.raw)

    def test_local_cleanup_failure_keeps_the_existing_stereo_measurements_and_wav(self):
        self.interrupt = False
        remove = os.remove
        def denied(path, *args, **kwargs):
            if str(path).endswith(".wav") and str(path).startswith(str(self.out)):
                raise PermissionError("raw WAV cleanup denied")
            return remove(path, *args, **kwargs)
        with patch.object(os, "remove", side_effect=denied), patch.dict(os.environ, RIG_KEEP_WAVS=""):
            left, right = self.arm()
        self.assertEqual(left["detected_clicks_s"], [.025])
        self.assertEqual(right["detected_clicks_s"], [])
        self.assertIn("cleanup denied", left["cleanup_error"])
        self.assertNotIn("read_error", left)
        receipt = json.loads(next((self.out / "16").glob("*-recovery.json")).read_text())
        self.assertEqual(receipt["status"], "cleanup failed")
        self.assertEqual((self.out / receipt["wav"]).read_bytes(), self.raw)

    def test_second_interrupt_in_reset_preserves_original_release_interrupt(self):
        report = self.rig.report
        def reset(code, *args):
            report(code, *args)
            if self.muted:
                raise KeyboardInterrupt("reset reply interrupted")
        with patch.object(self.rig, "report", reset):
            receipt = self.interrupted()
        self.assertIn("reset reply interrupted", receipt["read_error"])

    def test_second_interrupt_in_partial_fetch_preserves_original_and_records_remote(self):
        with patch.object(self.rig.device, "fetch", side_effect=KeyboardInterrupt("fetch interrupted")):
            receipt = self.interrupted()
        self.assertIn("fetch interrupted", receipt["error"])
        self.assertIsNone(receipt["wav"])
        self.assertEqual((self.remote / receipt["remote"]).read_bytes(), self.raw)

    def test_ordinary_failed_transfer_has_a_recovery_path_and_unqualified_stereo_readings(self):
        self.interrupt, self.fetch_error = False, True
        left, right = self.arm()
        for row in (left, right):
            self.assertIn("rsync unavailable", row["read_error"])
            self.assertNotIn("grid", row)
        receipt = json.loads(next((self.out / "16").glob("*-recovery.json")).read_text())
        self.assertEqual(receipt["status"], "unread")
        self.assertIsNone(receipt["wav"])
        self.assertTrue(self.muted)
        self.assertEqual((self.remote / receipt["remote"]).read_bytes(), self.raw)

    def test_interrupt_after_fetch_keeps_the_local_bytes_without_refetching_a_removed_remote(self):
        self.interrupt = False
        with patch.object(section16.wavmeasure, "analyze", side_effect=self.sent):
            with self.assertRaises(KeyboardInterrupt) as caught:
                self.arm()
        self.assertIs(caught.exception, self.sent)
        self.assertEqual(len(self.fetches), 1)
        self.assertTrue(self.muted)
        receipt = json.loads(next((self.out / "16").glob("*-recovery.json")).read_text())
        self.assertEqual((self.out / receipt["wav"]).read_bytes(), self.raw)
