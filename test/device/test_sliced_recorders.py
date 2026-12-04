"""Capture, lose the transfer and recover the same two registered recorder outputs."""

import hashlib
import json
import os
from pathlib import Path
import shutil
import tempfile
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import rig as rigmod
import sliced_recorders as recorder


# A local transport with separate endpoint storage. Only the copied bytes can be lost.
SSH = """#!/usr/bin/env python3
import os, shlex, subprocess, sys
args = shlex.split(sys.argv[-1])
os.environ["XDG_STATE_HOME"] = os.environ["REMOTE_STATE"]
if args[4] == "fetch" and os.environ.get("PAUSE_COPY"):
    import time
    data = subprocess.run(args, capture_output=True, check=True).stdout
    sys.stdout.buffer.write(data[:4096])
    sys.stdout.buffer.flush()
    open(os.environ["READY"], "w").close()
    parent = os.getppid()
    while os.getppid() == parent:
        time.sleep(.02)
    sys.exit(1)
if args[4] == "release" and os.environ.get("DROP_ACK"):
    subprocess.run(args, check=True)
    sys.exit(255)
if args[4] == "fetch" and os.environ.get("DAMAGE"):
    result = subprocess.run(args, capture_output=True, check=True)
    damaged = result.stdout[:4096] if os.environ["DAMAGE"] == "cut" else result.stdout[::-1]
    sys.stdout.buffer.write(damaged)
    sys.exit(1 if os.environ["DAMAGE"] == "cut" else 0)
os.execvp(args[0], args)
"""

JACK = """#!/usr/bin/env python3
import os, signal, sys, time
with open(sys.argv[sys.argv.index("-f") + 1], "wb", buffering=0) as out:
    out.write(b"partial")
    def finish(*args):
        out.write(b"-stopped")
        sys.exit(0)
    signal.signal(signal.SIGINT, finish)
    if os.environ.get("SLOW"):
        open(os.environ["READY"], "w").close()
        time.sleep(30)
    out.write(sys.argv[-1].encode() * 4096)
    sys.exit(int(bool(os.environ.get("HOST_FAIL")) and sys.argv[-1] == "host:stamp"))
"""


class SlicedRecorders(unittest.TestCase):
    def setUp(self):
        self.addCleanup((temp := tempfile.TemporaryDirectory()).cleanup)
        self.root = Path(temp.name)
        self.capture, self.ident = "a" * 32, "b" * 32
        self.folder = "12/sliced-link/" + self.capture
        self.out = self.root / self.folder
        self.original = self.root / "sliced-link" / self.capture
        self.original.mkdir(parents=True)
        self.rig = rigmod.Rig("unreachable.invalid", temp.name)
        self.take = {"id": self.ident}
        self.context = {"capture": self.capture}
        self.pair = SimpleNamespace(host_port="host:stamp", device_port="device:stamp")
        self.save("selected")
        self.device = self.out / ("device-" + self.ident + ".wav")
        self.host = self.out / ("host-" + self.ident + ".wav")
        for name, program in (("ssh", SSH), ("jack_rec", JACK)):
            path = self.root / name
            with path.open("x") as handle:
                handle.write(program)
            path.chmod(0o700)
        env = patch.dict(os.environ, {
            "XDG_STATE_HOME": str(self.root / "host-state"), "REMOTE_STATE": str(self.root / "device-state"),
            "PATH": temp.name + os.pathsep + os.environ["PATH"], "READY": str(self.root / "ready"),
        })
        env.start()
        self.addCleanup(env.stop)

    def save(self, phase):
        self.rig.save_json(self.folder, self.ident + "-" + phase, self.take, run=self.context)

    def capture_once(self):
        with recorder.recordings(self.rig, self.folder, self.context, self.pair, self.take, self.save):
            pass

    def recover(self):
        recorder.recover_owned_recorders(self.rig, self.original, self.capture)

    def test_each_endpoint_retains_its_ports_bytes_and_checksum(self):
        self.capture_once()
        self.assertEqual(self.take["ports"], {"host": ["LinkHut:out_1", "host:stamp"],
                         "device": [*rigmod.ENGINE_OUT, "crone:output_1", "crone:output_2", "device:stamp"]})
        for side in ("host", "device"):
            expected = b"partial" + (side + ":stamp").encode() * 4096
            self.assertEqual(self.take["files"][side], {
                "name": getattr(self, side).name, "sha256": hashlib.sha256(expected).hexdigest(),
                "size": len(expected)})
        self.assertEqual(self.take["recorder_errors"], [])
        self.assertLess(*self.take["recorded_interval"])

    def test_device_wav_survives_an_independent_host_recorder_failure(self):
        with patch.dict(os.environ, HOST_FAIL="yes"), self.assertRaisesRegex(RuntimeError, "host"):
            self.capture_once()
        self.assertEqual(self.take["files"]["device"]["size"], len(self.device.read_bytes()))
        self.assertIn("host", str(self.take["recorder_errors"]))

    def check_recovery(self, damage):
        with patch.dict(os.environ, DAMAGE=damage), self.assertRaisesRegex(RuntimeError, "device"):
            self.capture_once()
        self.assertFalse(self.device.exists())
        self.assertNotIn("device", self.take["files"])
        host = self.host.read_bytes()
        spools = list((self.root / "device-state").rglob("*.wav"))
        self.assertEqual(len(spools), 1)
        expected = spools[0].read_bytes()
        self.assertEqual(expected, b"partial" + b"device:stamp" * 4096)
        self.recover()
        self.assertEqual(self.device.read_bytes(), expected)
        self.assertFalse(spools[0].exists())
        self.assertEqual(self.host.read_bytes(), host)
        receipt = self.out / (self.ident + "-orphaned-recorders.json")
        before = receipt.read_bytes()
        data = json.loads(before)
        self.assertFalse(data["complete"])
        self.assertEqual(data["files"]["device"]["sha256"], hashlib.sha256(expected).hexdigest())
        self.recover()
        self.assertEqual(receipt.read_bytes(), before)

    def test_interrupted_transport_is_recovered_from_the_original_full_spool(self):
        self.check_recovery("cut")

    def test_same_length_corrupt_transfer_keeps_the_original_full_spool(self):
        self.check_recovery("corrupt")

    def test_interrupted_recorders_are_retained_with_the_original_owners_hashes(self):
        with self.device.open("xb") as out:
            out.write(b"partial")
        self.recover()
        receipt = self.out / (self.ident + "-orphaned-recorders.json")
        data = json.loads(receipt.read_bytes())
        self.assertEqual(data["files"], {"device": {
            "name": self.device.name, "size": 7, "sha256": hashlib.sha256(b"partial").hexdigest()}})
        self.recover()
        self.assertEqual(len(list(self.out.glob("*-orphaned-recorders.json"))), 1)

    def test_parent_loss_stops_writer_promptly_and_preserves_partial_audio(self):
        with patch.dict(os.environ, SLOW="yes"):
            proc = recorder.start_recorder(self.rig, "device", ["device:stamp"], self.device)
            try:
                deadline = time.monotonic() + 4
                while not (self.root / "ready").exists() and time.monotonic() < deadline:
                    time.sleep(0.02)
                self.assertTrue((self.root / "ready").exists())
                proc.stdin.close()
                self.assertNotEqual(proc.wait(timeout=4), 0)
            finally:
                proc.stdin.close()
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=4)
        self.recover()
        self.assertEqual(self.device.read_bytes(), b"partial-stopped")

    def test_previous_verified_archive_survives_loss_of_the_release_reply(self):
        with patch.dict(os.environ, DROP_ACK="1"), self.assertRaisesRegex(RuntimeError, "device"):
            self.capture_once()
        expected = self.device.read_bytes()
        self.assertEqual(list((self.root / "device-state").rglob("*.wav")), [])
        self.recover()
        self.assertEqual(self.device.read_bytes(), expected)
        self.assertTrue(self.device.with_suffix(".released.json").is_file())

    def test_the_durable_endpoint_owner_recovers_even_if_selected_journal_was_lost(self):
        with patch.dict(os.environ, DAMAGE="cut"), self.assertRaises(RuntimeError):
            self.capture_once()
        (self.out / (self.ident + "-selected.json")).unlink()
        self.recover()
        self.assertEqual(self.device.read_bytes(), b"partial" + b"device:stamp" * 4096)

    def test_an_archive_from_another_capture_cannot_release_the_original_spool(self):
        with patch.dict(os.environ, DAMAGE="cut"), self.assertRaises(RuntimeError):
            self.capture_once()
        other = "c" * 32
        wrong_folder = self.out.with_name(other)
        shutil.copytree(self.out, wrong_folder)
        with self.assertRaisesRegex(RuntimeError, "original capture"):
            recorder.recover_owned_recorders(self.rig, self.original.with_name(other), other)
        self.assertFalse((wrong_folder / self.device.name).exists())
        self.assertEqual(len(list((self.root / "device-state").rglob("*.wav"))), 1)
        self.recover()

    def test_mismatched_existing_final_is_preserved_with_its_original_spool(self):
        with patch.dict(os.environ, DAMAGE="cut"), self.assertRaises(RuntimeError):
            self.capture_once()
        with self.device.open("xb") as output:
            output.write(b"foreign")
        with self.assertRaisesRegex(RuntimeError, "differs"):
            self.recover()
        self.assertEqual(self.device.read_bytes(), b"foreign")
        self.assertEqual(len(list((self.root / "device-state").rglob("*.wav"))), 1)

    def test_collector_killed_during_copy_recovers_and_retires_its_abandoned_partial(self):
        import subprocess
        import sys

        script = """
import json, os, sys
from pathlib import Path
from types import SimpleNamespace
import rig, sliced_recorders as sr
out, capture, ident = sys.argv[1:]
r = rig.Rig("unreachable.invalid", out)
folder = "12/sliced-link/" + capture
take = {"id": ident}
context = {"capture": capture}
def save(phase): r.save_json(folder, ident + "-" + phase, take, run=context)
with sr.recordings(r, folder, context, SimpleNamespace(host_port="host:stamp", device_port="device:stamp"), take, save):
    pass
"""
        with patch.dict(os.environ, PAUSE_COPY="1"):
            proc = subprocess.Popen(
                [sys.executable, "-B", "-c", script, str(self.root), self.capture, self.ident],
                cwd=Path(recorder.__file__).parent)
            try:
                until = time.monotonic() + 5
                while not (self.root / "ready").exists() and time.monotonic() < until:
                    time.sleep(.02)
                self.assertTrue((self.root / "ready").exists())
                partial = [p for p in self.out.iterdir() if p.stat().st_size == 4096]
                self.assertEqual(len(partial), 1)
            finally:
                proc.kill()
                proc.wait(timeout=3)
        self.recover()
        self.assertEqual(self.device.read_bytes(), b"partial" + b"device:stamp" * 4096)
        self.assertFalse(partial[0].exists())
        self.assertTrue(self.host.is_file())

    def test_silent_open_transport_expires_before_the_hard_recording_limit(self):
        import subprocess
        import sys

        key = "-".join((self.capture, self.ident, "host", "c" * 32))
        with patch.dict(os.environ, SLOW="yes"):
            proc = subprocess.Popen(
                [sys.executable, "-B", recorder.__file__, "record", key, "78", "host:stamp"],
                stdin=subprocess.PIPE)
            try:
                with self.subTest("a silent SSH session must stop its JACK client promptly"):
                    self.assertNotEqual(proc.wait(timeout=7), 0)
            finally:
                proc.stdin.close()
                proc.wait(timeout=4)
        [spool] = (self.root / "host-state").rglob("*.wav")
        self.assertEqual(spool.read_bytes(), b"partial-stopped")
