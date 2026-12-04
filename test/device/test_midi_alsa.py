"""Offline tests for the sequencer transport; never open an ALSA endpoint."""
import ctypes
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import midi_alsa as midi


NONCE = "cafe1234" * 4


class Clock:
    def __init__(self):
        self.now = 1_000_000_000

    def read(self):
        self.now += 150
        return self.now

    def sleep(self, seconds):
        self.now += round(seconds * 1e9)


class FakeSequencer:
    def __init__(self):
        self.links = []
        self.messages = []
        self.source = "130:0"
        self.sink = "130:1"

    def inspect(self):
        return {"target": "128:0", "caps": midi.DUPLEX_CAPS, "pid": 42, "exe": "/home/musician/norns/build/norns/norns",
                "client_name": "Virtual RawMIDI", "port_name": "Virtual RawMIDI",
                "subscriptions": sorted(self.links)}

    def ports(self):
        return self.source, self.sink

    def connect(self, sender, dest):
        self.links.append([sender, dest])

    def send(self, data):
        self.messages.append(data)

    def receive(self):
        return None


class Transport(unittest.TestCase):
    def test_each_trial_checks_peer_and_one_way_subscription_before_ready(self):
        for case in midi.CASES:
            seq = FakeSequencer()
            with self.subTest(case=case):
                meta = midi.prepare(seq, "128:0", case, NONCE)
                expected = ([[seq.source, "128:0"]] if case.startswith("w") or case == "in_on"
                            else [["128:0", seq.sink]] if case == "out_on" else [])
                self.assertEqual(meta["subscriptions"], expected)
                self.assertEqual(meta["target"], "128:0")
                self.assertEqual(meta["source"], seq.source)
                self.assertEqual(meta["sink"], seq.sink)
                self.assertEqual(meta["nonce"], NONCE)
        seq = FakeSequencer()
        seq.links.append(["12:3", "128:0"])
        with self.assertRaises(ValueError):
            midi.prepare(seq, "128:0", "in_on", NONCE)
        self.assertEqual(seq.links, [["12:3", "128:0"]])
        with self.assertRaises(ValueError):
            midi.prepare(FakeSequencer(), "77:0", "in_on", NONCE)

    def test_peer_identity_requires_unique_norns_binary_pid_and_duplex_port(self):
        row = {"target": "128:0", "pid": 31, "client_name": "Virtual RawMIDI",
               "port_name": "Virtual RawMIDI", "caps": midi.DUPLEX_CAPS}
        exe = lambda pid: {31: str(Path.home() / "norns/build/norns/norns"), 32: "/opt/other/build/norns/norns"}.get(pid)
        self.assertEqual(midi.choose_target([dict(row, pid=32), row], exe)["pid"], 31)
        for invalid in ([], [dict(row, pid=32)], [dict(row, caps=1)], [row, dict(row, target="128:1")]):
            with self.assertRaises(ValueError):
                midi.choose_target(invalid, exe)

    def test_replay_uses_recorded_device_home_and_rejects_legacy_or_wrapper_process(self):
        row = {"target": "128:0", "pid": 31, "client_name": "Virtual RawMIDI",
               "port_name": "Virtual RawMIDI", "caps": midi.DUPLEX_CAPS}
        for home in ("/home/pi", "/home/musician"):
            exe = home + "/norns/build/norns/norns"
            self.assertEqual(midi.choose_target([row], lambda _: exe, norns_home=home)["exe"], exe)
            for wrong in ("matron/matron", "ws-wrapper/ws-wrapper", "other/norns"):
                with self.assertRaises(ValueError):
                    midi.choose_target([row], lambda _: home + "/norns/build/" + wrong, norns_home=home)

    def test_workload_deadlines_and_finals_and_exact_raw_messages(self):
        for voices in (0, 1, 7):
            clock, seq = Clock(), FakeSequencer()
            evidence = midi.exercise(seq, "w" + str(voices), NONCE, clock.read, clock.sleep)
            rows = evidence["sent"]
            self.assertEqual(len(rows), 2 + voices * 1500)
            self.assertEqual([r["bytes"] for r in rows], seq.messages)
            self.assertEqual(rows[0]["bytes"], [0x97, 60, 96])
            self.assertTrue(all(r["ns"] >= r["deadline_ns"] for r in rows))
            self.assertEqual(sum(r["bytes"] == [0x87, 60, 0] for r in rows), 1)
            for v in range(1, voices + 1):
                bends = [r for r in rows if r["bytes"][0] == 0xe0 + v - 1]
                self.assertEqual(len(bends), 1500)
                self.assertEqual([r["deadline_ns"] - evidence["start_ns"] for r in bends],
                                 [i * 10**9 // 300 for i in range(1500)])
                self.assertEqual(bends[-1]["bytes"][1] + (bends[-1]["bytes"][2] << 7),
                                 midi.wheel_value(v, 1499))
            self.assertGreaterEqual(evidence["end_ns"] - evidence["start_ns"], 5_000_000_000)

    def test_negative_input_sends_identical_fingerprint_and_output_never_injects(self):
        for case in ("in_on", "in_off", "out_on", "out_off"):
            clock, seq = Clock(), FakeSequencer()
            evidence = midi.exercise(seq, case, NONCE, clock.read, clock.sleep)
            self.assertEqual(seq.messages, midi.fingerprint(NONCE)["input"] if case.startswith("in_") else [])
            self.assertEqual(evidence["captured"], [])
        self.assertNotEqual(midi.fingerprint(NONCE), midi.fingerprint("0" * 32))

    def test_output_capture_keeps_exact_bytes_source_destination_and_clock(self):
        seq, clock = FakeSequencer(), Clock()
        raw = midi.fingerprint(NONCE)["output"]
        queue = [{"bytes": data, "source": "128:0", "dest": seq.sink} for data in raw]
        seq.receive = lambda: queue.pop(0) if queue else None
        result = midi.exercise(seq, "out_on", NONCE, clock.read, clock.sleep)
        self.assertEqual([r["bytes"] for r in result["captured"]], raw)
        self.assertEqual(len(set(r["ns"] for r in result["captured"])), 2)
        for row in result["captured"]:
            self.assertEqual((row["source"], row["dest"]), ("128:0", seq.sink))
            self.assertTrue(result["start_ns"] <= row["ns"] <= result["end_ns"])
        self.assertEqual(seq.messages, [])

    def test_directory_is_fresh_private_and_beneath_rig_root(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "rig"
            folder = root / "trial"
            folder.mkdir(parents=True)
            self.assertEqual(midi.trial_folder(str(folder), root), folder)
            (folder / "ready.json").touch()
            with self.assertRaises(ValueError):
                midi.trial_folder(str(folder), root)
            other = Path(tmp) / "other"
            other.mkdir()
            (root / "link").symlink_to(other)
            for name in (other, root / "link", root):
                with self.assertRaises(ValueError):
                    midi.trial_folder(str(name), root)

    def test_trial_closes_all_its_links_after_an_interrupted_handshake(self):
        class ContextSequencer(FakeSequencer):
            def __enter__(self):
                return self

            def __exit__(self, *exc):
                self.links.clear()

            def loss_counts(self, _target):
                return {"capture": 0, "peer": 0}

        seq = ContextSequencer()
        with tempfile.TemporaryDirectory() as tmp, patch.object(midi, "Sequencer", return_value=seq):
            folder = Path(tmp)
            with patch.object(midi.time, "sleep", side_effect=TimeoutError("lost host")):
                with self.assertRaisesRegex(TimeoutError, "lost host"):
                    midi.trial(folder, "128:0", "in_on", NONCE)
            self.assertEqual(json.loads((folder / "ready.json").read_text())["subscriptions"],
                             [[seq.source, "128:0"]])
            self.assertIs(json.loads((folder / "transport.json").read_text())["ok"], False)
            self.assertFalse(seq.links)

    def test_started_receipt_identifies_exercise_clock_origin_before_output_collection(self):
        class ContextSequencer(FakeSequencer):
            def __enter__(self):
                return self

            def __exit__(self, *exc):
                self.links.clear()

            def loss_counts(self, _target):
                return {"capture": 0, "peer": 0}

        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            seq, clock = ContextSequencer(), Clock()
            exercise = midi.exercise
            def exercise_after_receipt(*args, **kwargs):
                started = json.loads((folder / "started.json").read_text())
                self.assertEqual(started, {"nonce": NONCE, "case": "out_on", "target": "128:0",
                                           "start_ns": kwargs["start_ns"]})
                clock.now = started["start_ns"]
                return exercise(*args, clock=clock.read, sleep=clock.sleep, **kwargs)
            with patch.object(midi, "Sequencer", return_value=seq), \
                    patch.object(midi.time, "sleep", side_effect=lambda _: (folder / "go").touch()), \
                    patch.object(midi, "exercise", exercise_after_receipt):
                midi.trial(folder, "128:0", "out_on", NONCE)
            result = json.loads((folder / "transport.json").read_text())
            self.assertEqual(result["start_ns"], json.loads((folder / "started.json").read_text())["start_ns"])
            self.assertGreaterEqual(result["end_ns"] - result["start_ns"], 3_000_000_000)

    def test_loss_counts_must_match_before_and_after(self):
        class Lossy(FakeSequencer):
            def __enter__(self):
                return self

            def __exit__(self, *exc):
                self.links.clear()

            def loss_counts(self, _target):
                return {"capture": int(self.go), "peer": 0}

        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            seq = Lossy()
            seq.go = False
            def do_exercise(*args, **kwargs):
                seq.go = True
                return {}
            def prepare_go(*_):
                (folder / "go").touch()
            with patch.object(midi, "Sequencer", return_value=seq), patch.object(midi.time, "sleep", prepare_go), \
                    patch.object(midi, "exercise", do_exercise):
                with self.assertRaisesRegex(ValueError, "ALSA lost"):
                    midi.trial(folder, "128:0", "out_on", NONCE)
            self.assertFalse(seq.links)

    def test_header_abi_and_real_codec_without_a_sequencer(self):
        cc = os.environ.get("CC", "cc")
        with tempfile.TemporaryDirectory() as tmp:
            prog = Path(tmp) / "abi"
            try:
                subprocess.run([cc, "-x", "c", "-o", str(prog), "-"], text=True,
                               input=("#include <alsa/asoundlib.h>\n#include <stddef.h>\n"
                                      "int main(void){printf(\"%zu %zu %zu %zu %zu\",sizeof(snd_seq_event_t),"
                                      "offsetof(snd_seq_event_t,queue),offsetof(snd_seq_event_t,source),"
                                      "offsetof(snd_seq_event_t,dest),offsetof(snd_seq_event_t,data));}"),
                               capture_output=True, check=True)
            except (FileNotFoundError, subprocess.CalledProcessError):
                self.skipTest("ALSA development headers and a C compiler needed for layout cross-check")
            self.assertEqual(list(map(int, subprocess.check_output([str(prog)]).split())), [
                ctypes.sizeof(midi.Event), midi.Event.queue.offset, midi.Event.source.offset,
                midi.Event.dest.offset, midi.Event.data.offset])
        with midi.Codec(midi.api()) as codec:
            for raw in midi.fingerprint(NONCE)["input"] + [[0xf8], [0xb6, 74, 85]]:
                event = codec.encode(raw)
                self.assertEqual(codec.decode(ctypes.pointer(event)), raw)


if __name__ == "__main__":
    unittest.main()
