"""Qualification of the actual §16.2 large ordinary take on its recorder clock."""
from contextlib import ExitStack, contextmanager
import copy
import json
from pathlib import Path
import shutil
import struct
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import judge
import rejudge
from rig import new_evidence
import section16
import wavmeasure as wm


class LargeReference(unittest.TestCase):
    def replay(self, rig, out):
        rule = next(run for item, _, run in rejudge.ENTRIES if item == "16.2")
        return rule(rig, json.loads(json.dumps(out)))

    def test_unmarked_size_reference_does_not_decide_duration(self):
        from tests import Section16
        out = Section16().moves(size={"tail_at_size_s": .2})
        state, what = self.replay(None, out)
        self.assertEqual(state, judge.NOT_YET, what)
        self.assertIn("ordinary 0.8 stop timing unverified", what)
        out["right_channel"]["size"]["small_after"]["peak_db"] = -33.65
        self.assertEqual(self.replay(None, out)[0], judge.FAILED)
        self.assertIn("small_after rebounded to -33.65", self.replay(None, out)[1])

    @contextmanager
    def acquired(self, early=False, stop_frame=16000, marker=True, rate=4000, decay=4.4, alter_wav=None):
        import large_reference
        from tests import Section16, Section16Remaining
        from test_reverb_raw import ReverbRaw
        with ExitStack() as stack:
            rig, source = ReverbRaw().rig_fixture(stack)
            rig.device.fetch = shutil.copyfile
            original_start = rig.record_start
            def start(*args, **kwargs):
                handle = original_start(*args, **kwargs)
                stack.callback(handle["process"].stdout.close)
                return handle
            rig.record_start = start
            out = Section16().moves()
            out["fdn_capture"]["unit"] = out["matched_fdn"]["unit"] = rig.host
            period, origin = 64, 8192
            def signal(left):
                # A persistent 8 dB drop at 100 ms can precede the actual end of the drive.
                return [(.08 if early and left and n >= 400 else .2) * (-1) ** n
                        * 10 ** (-max(0, n / rate - decay) / .9) for n in range(10 * rate)]
            @contextmanager
            def observe(_, capture):
                token = capture["id"]
                gate, frozen, markers = [], [], [0.] * (10 * rate)
                for n in range(0, len(markers), period):
                    packet = bytes.fromhex(token) + (origin + n).to_bytes(4, "big")
                    markers[n:n + 21] = [-.75] + [.125 + b / 512 for b in packet]
                    mark = [origin + n, origin + n + 2]
                    gate.append([*mark, int(n < stop_frame)])
                    frozen.append([*mark, 0])
                capture.update(timing_method="JACK frame marker", server_nodes=[7, 8], fdn_after=8,
                               frame_clock={"record": {"id": token, "nodes": [7, 8], "rate": rate,
                                            "period": period, "xruns": 0,
                                            "observations": {"gate": gate, "frozen": frozen}}})
                audio = [signal(True), signal(False)]
                if marker:
                    audio.append(markers)
                wm.write_wav(new_evidence(str(source)), rate, audio)
                if alter_wav:
                    altered = alter_wav(source.read_bytes())
                    new_evidence(source).write_bytes(altered)
                yield "strata16-" + token[:16] + ":frames" if marker else None
            action = 100 + stop_frame / rate
            clock = SimpleNamespace(sleep=lambda _: None, monotonic=iter((100, action, action + .1, 110.25)).__next__)
            stack.enter_context(patch.object(section16.toggle_frames, "observe", observe))
            fixture = Section16Remaining()
            stack.enter_context(patch.multiple(section16, time=clock, play=lambda *_: None, stop=lambda *_: None,
                                 toggle_readbacks=lambda _, expected: expected))
            with patch.object(section16, "toggle_drive", side_effect=[fixture.toggle_drive_reading(True),
                                                                    fixture.toggle_drive_reading(False)]):
                large_reference.collect(rig, out)
            yield rig, out

    def test_the_owned_pcm_decides_rebounds_even_without_a_stop_clock(self):
        from large_reference import verdict

        def rebound(body):
            channels = int.from_bytes(body[22:24], "little")
            data = bytearray(body)
            for n in range(32000, 32400):
                struct.pack_into("<h", data, 44 + 2 * channels * n, (-1) ** n * 82)
            return bytes(data)

        for mode in ("invented", "actual", "unmarked", "no gate"):
            with self.subTest(mode=mode), self.acquired(marker=mode != "unmarked",
                    alter_wav=None if mode == "invented" else rebound) as (rig, out):
                out["size"]["large_after"]["peak_db"] = -21 if mode == "invented" else -40
                if mode == "no gate":
                    out["large_reference"]["frame_clock"].pop("record")
                before = copy.deepcopy(out)
                for evaluate in (verdict, self.replay):
                    state, detail = evaluate(rig, out)
                    self.assertEqual(state, judge.NOT_YET if mode == "invented" else judge.FAILED, detail)
                    left, right = detail.split("; right: ")
                    self.assertIn("cached ordinary 0.8", left)
                    self.assertNotIn("large_after rebounded to -21", detail)
                    self.assertEqual("large_after rebounded to -35.88" in left, mode != "invented")
                    self.assertNotIn("large_after rebounded", right)
                    if mode in ("unmarked", "no gate"):
                        self.assertNotIn("stop to -40 dB", detail)
                    else:
                        self.assertIn("stop to -40 dB", right)
                self.assertEqual(out, before)

    def test_missing_or_contradicted_owned_source_cannot_supply_a_cached_fault(self):
        from large_reference import verdict

        def ambiguous(body):
            silent = bytes(len(body) - 44)
            data = body[:36] + b"data" + len(silent).to_bytes(4, "little") + silent + body[36:]
            return data[:4] + (len(data) - 8).to_bytes(4, "little") + data[8:]

        for damage in ("ambiguous", "wrong case", "missing WAV", "missing manifest", "missing all summary IDs"):
            with self.subTest(damage=damage), self.acquired(alter_wav=ambiguous if damage == "ambiguous" else None) as (rig, out):
                raw = out["large_reference"]["raw"]
                out["size"]["large_after"]["peak_db"] = -21
                if damage == "wrong case":
                    out["large_reference"]["case"] = "1" * 32
                elif damage == "missing WAV":
                    new_evidence(Path(rig.out, "16", raw["local"]))
                elif damage in ("missing manifest", "missing all summary IDs"):
                    out.pop("large_reference")
                    if damage == "missing all summary IDs":
                        for row in (out, out["right_channel"]):
                            for key in ("large_capture", "large_channel", "large_fall_s"):
                                row["size"].pop(key)
                for evaluate in (verdict, self.replay):
                    state, detail = evaluate(rig, out)
                    self.assertEqual(state, judge.NOT_YET, detail)
                    self.assertNotIn("large_after rebounded", detail)
                    diagnosis = "missing" if damage.startswith("missing") else "rejected"
                    self.assertIn("ordinary 0.8 source " + diagnosis, detail)
                out["right_channel"]["size"]["small_after"]["peak_db"] = -22
                self.assertIn("small_after rebounded to -22", self.replay(rig, out)[1])
                self.assertEqual(self.replay(rig, out)[0], judge.FAILED)

    def test_missing_right_summary_keeps_a_verified_right_only_rebound(self):
        from large_reference import verdict

        def rebound(body):
            data = bytearray(body)
            for n in range(32000, 32400):
                struct.pack_into("<h", data, 44 + 6 * n + 2, (-1) ** n * 82)
            return bytes(data)

        for audible in (False, True):
            with self.acquired(alter_wav=rebound if audible else None) as (rig, original):
                from tests import Section16
                original["small_reference_state"] = {"before": dict(section16.SMALL_REFERENCE),
                        "after": dict(section16.SMALL_REFERENCE), "clock": Section16.stage_clock("small_reference")}
                for row in (original, original["right_channel"]):
                    for arm in ("small_after", "released_after"):
                        row["size"][arm]["fall_wav_s"] = 15
                self.assertEqual(section16.size_tail_placements(original), (True, True))
                for missing in ("size", "empty", "absent", "bad size", "bad row", "bad left size"):
                    with self.subTest(audible=audible, missing=missing):
                        out = copy.deepcopy(original)
                        if missing == "size":
                            out["right_channel"].pop("size")
                        elif missing == "empty":
                            out["right_channel"].clear()
                        elif missing == "bad size":
                            out["right_channel"]["size"] = "incomplete"
                        elif missing == "bad row":
                            out["right_channel"] = "incomplete"
                        elif missing == "bad left size":
                            out["size"] = "incomplete"
                        else:
                            out.pop("right_channel")
                        for evaluate in (verdict, self.replay):
                            state, detail = evaluate(rig, out)
                            self.assertEqual(state, judge.FAILED if audible else judge.NOT_YET, detail)
                            left, right = detail.split("; right: ")
                            self.assertNotIn("large_after rebounded", left)
                            self.assertEqual("large_after rebounded to -35.88" in right, audible)
                            self.assertIn("ordinary 0.8 stop timing unverified", left if missing == "bad left size" else right)

    def test_after_stop_and_early_sibling_on_the_same_owned_recording(self):
        for early in (False, True):
            with self.subTest(early=early), self.acquired(early) as (rig, out):
                state, detail = self.replay(rig, out)
                self.assertEqual(state, judge.NOT_YET if early else judge.PASSED, detail)
                left, right = detail.split("; right: ")
                self.assertIn("s from the acoustic fall", right)
                if early:
                    self.assertIn("from the acoustic fall (stop-to-crossing unverified)", left)
                self.assertIn("after stop", right)
                self.assertIn("stop to -40 dB", right)
                self.assertIn("before stop" if early else "after stop", left)
                self.assertEqual("stop to -40 dB" in left, not early)
                self.assertTrue(Path(rig.out, "16", out["large_reference"]["raw"]["local"]).is_file())

    def test_sealed_malformed_wav_cannot_place_a_stop(self):
        from large_reference import verdict

        def damaged(body):
            # The fixture writer emits a canonical PCM header with its data size at 40.
            data = bytearray(body)
            if defect == "partial frame":
                data[40:44] = (len(data) - 44 + 1).to_bytes(4, "little")
                data.extend(b"\x12\x00")  # one PCM byte plus its RIFF pad
                data[4:8] = (len(data) - 8).to_bytes(4, "little")
            else:
                offset = {"RIFF length": 4, "data length": 40, "byte rate": 28, "block alignment": 32}[defect]
                width = 2 if defect == "block alignment" else 4
                old = int.from_bytes(data[offset:offset + width], "little")
                data[offset:offset + width] = (old + 2).to_bytes(width, "little")
            return bytes(data)

        for defect in ("RIFF length", "data length", "partial frame", "block alignment", "byte rate"):
            with self.subTest(defect=defect), self.acquired(alter_wav=damaged) as (rig, out):
                raw = out["large_reference"]["raw"]
                self.assertTrue(raw["transferred"])
                self.assertTrue(Path(rig.out, "16", raw["local"]).is_file())
                for evaluate in (verdict, self.replay):
                    state, detail = evaluate(rig, out)
                    self.assertEqual(state, judge.NOT_YET, detail)
                    self.assertNotIn("stop to -40 dB", detail)
                out["right_channel"]["size"]["small_after"]["peak_db"] = -22
                for evaluate in (verdict, self.replay):
                    state, detail = evaluate(rig, out)
                    self.assertEqual(state, judge.FAILED, detail)
                    self.assertIn("small_after rebounded to -22", detail)

    def test_only_unambiguous_fmt_and_data_chunks_qualify_a_marked_capture(self):
        from large_reference import verdict

        def changed_chunks(body):
            fmt, samples = body[12:36], body[36:]
            if layout == "second data":
                silent = bytes(len(samples) - 8)
                chunks = fmt + b"data" + len(silent).to_bytes(4, "little") + silent + samples
            elif layout == "second format":
                stereo = bytearray(fmt)
                stereo[10:12] = (2).to_bytes(2, "little")
                stereo[16:20] = (16000).to_bytes(4, "little")
                stereo[20:22] = (4).to_bytes(2, "little")
                chunks = stereo + fmt + samples
            elif layout == "data before format":
                chunks = samples + fmt
            else:
                chunks = fmt + b"JUNK\x03\x00\x00\x00abc\x00" + samples
            return b"RIFF" + (4 + len(chunks)).to_bytes(4, "little") + b"WAVE" + chunks

        for layout in ("second data", "second format", "data before format", "padded metadata"):
            with self.subTest(layout=layout), self.acquired(alter_wav=changed_chunks) as (rig, out):
                raw = out["large_reference"]["raw"]
                self.assertTrue(raw["transferred"])
                self.assertTrue(Path(rig.out, "16", raw["local"]).is_file())
                expected = judge.PASSED if layout == "padded metadata" else judge.NOT_YET
                for evaluate in (verdict, self.replay):
                    state, detail = evaluate(rig, out)
                    self.assertEqual(state, expected, detail)
                out["right_channel"]["size"]["small_after"]["peak_db"] = -22
                for evaluate in (verdict, self.replay):
                    self.assertEqual(evaluate(rig, out)[0], judge.FAILED)

    def test_only_the_stock_jack_rec_encoding_qualifies_the_stop(self):
        from large_reference import verdict

        def encoded(body):
            fmt = bytearray(body[20:36])
            pcm = body[44:]
            if encoding.startswith("extensible"):
                fmt[:2] = (0xfffe).to_bytes(2, "little")
                guid = bytes.fromhex("0100000000001000800000aa00389b71")
                if encoding == "extensible unknown":
                    guid = guid[:2] + b"\xef" * 14
                if encoding == "extensible truncated":
                    guid = guid[:2]
                fmt += struct.pack("<HHI", 22, 16, 0) + guid
            elif encoding == "long PCM format":
                fmt += b"\0\0"
            elif encoding == "IEEE float":
                samples = [value / 32768 for value, in struct.iter_unpack("<h", pcm)]
                pcm = struct.pack("<%df" % len(samples), *samples)
                fmt = struct.pack("<HHIIHH", 3, 3, 4000, 48000, 12, 32)
            chunks = (b"fmt " + len(fmt).to_bytes(4, "little") + fmt
                      + b"JUNK\x03\x00\x00\x00abc\x00" + b"data" + len(pcm).to_bytes(4, "little") + pcm)
            return b"RIFF" + (4 + len(chunks)).to_bytes(4, "little") + b"WAVE" + chunks

        for encoding in ("stock", "IEEE float", "long PCM format", "extensible PCM",
                         "extensible unknown", "extensible truncated"):
            with self.subTest(encoding=encoding), self.acquired(alter_wav=encoded) as (rig, out):
                raw = out["large_reference"]["raw"]
                folder = Path(rig.out, "16")
                self.assertTrue((folder / raw["local"]).is_file())
                expected = judge.PASSED if encoding == "stock" else judge.NOT_YET
                for evaluate in (verdict, self.replay):
                    state, detail = evaluate(rig, out)
                    self.assertEqual(state, expected, detail)
                out["right_channel"]["size"]["small_after"]["peak_db"] = -22
                for evaluate in (verdict, self.replay):
                    state, detail = evaluate(rig, out)
                    self.assertEqual(state, judge.FAILED, detail)
                    self.assertIn("small_after rebounded to -22", detail)
                closed = json.loads((folder / ("rm-tail-" + raw["id"] + "-closed.json")).read_bytes())
                self.assertEqual(closed["expected_format"], "stock jack_rec 16-bit PCM with a 16-byte fmt chunk")

    def test_unavailable_observer_preserves_ordinary_stereo_capture(self):
        with self.acquired(marker=False) as (rig, out):
            wav = Path(rig.out, "16", out["large_reference"]["raw"]["local"])
            self.assertEqual(len(wm.read_wav(str(wav))[1]), 2)
            self.assertIsNotNone(out["size"]["large_after"]["trace"])
            self.assertIsNotNone(out["right_channel"]["size"]["large_after"]["trace"])
            state, detail = self.replay(rig, out)
            self.assertEqual(state, judge.NOT_YET, detail)
            self.assertIn("ordinary 0.8 stop timing unverified", detail)
            self.assertNotIn("stop to -40 dB", detail)

    def test_fall_window_straddling_the_stop_is_unqualified(self):
        # Acoustic fall spans [4.550, 4.600) s. The gate changes inside it.
        with self.acquired(stop_frame=18240) as (rig, out):
            state, detail = self.replay(rig, out)
            self.assertEqual(state, judge.NOT_YET, detail)
            self.assertIn("overlaps stop interval", detail)
            self.assertNotIn("stop to -40 dB", detail)

    def test_half_open_fall_edges_are_exact_at_48_khz(self):
        import toggle_frames
        with self.acquired(rate=48000, decay=3.95, stop_frame=196736) as (rig, original):
            self.assertEqual(original["size"]["large_fall_s"], 4.1)
            # The original 50 ms analysis window is [196800, 199200).
            # The recorder-frame observation can meet either edge exactly.
            for edge, target, expected in ((1, 196800, "after stop"), (1, 196801, "overlaps stop interval"),
                                           (0, 199199, "overlaps stop interval"), (0, 199200, "before stop")):
                with self.subTest(edge=edge, target=target):
                    out = copy.deepcopy(original)
                    take = out["large_reference"]
                    before = toggle_frames.event_frames(take, "reference")["stop"]
                    shift = target - before[edge]
                    for observation in take["frame_clock"]["record"]["observations"]["gate"]:
                        observation[0] += shift
                        observation[1] += shift
                    state, detail = self.replay(rig, out)
                    self.assertIn("4.100 s, " + expected, detail)
                    self.assertEqual(state, judge.PASSED if expected == "after stop" else judge.NOT_YET)
                    self.assertIn("crossing at WAV 5.84998 s", detail)

    def test_closed_wav_from_another_device_cannot_certify_this_case(self):
        with self.acquired() as (rig, out):
            raw = out["large_reference"]["raw"]
            raw["target"] = "norns@other-host"
            for label in ("source", "closed"):
                name = f"rm-tail-{raw['id']}-{label}.json"
                path = Path(rig.out, "16", name)
                record = json.loads(path.read_bytes())
                record["target"] = raw["target"]
                new_evidence(path).write_text(json.dumps(record))
            self.assertEqual(self.replay(rig, out)[0], judge.NOT_YET)

    def test_replay_refuses_mismatched_wav_observations_or_side(self):
        with self.acquired() as (rig, original):
            for damage in ("session", "unit", "commit", "nodes", "ports", "observer", "side", "row", "chronology", "wav"):
                out = copy.deepcopy(original)
                capture = out["large_reference"]
                with self.subTest(damage=damage):
                    if damage == "session":
                        out["fdn_capture"]["capture"] = "0" * 32
                    elif damage in ("unit", "commit"):
                        out["fdn_capture"][damage] = "another run"
                        out["matched_fdn"][damage] = "another run"
                    elif damage == "observer":
                        capture["frame_clock"]["cleanup_error"] = "observer exit unconfirmed"
                    elif damage == "nodes":
                        capture["fdn_after"] += 1
                    elif damage == "ports":
                        capture["raw"]["ports"].reverse()
                    elif damage == "side":
                        out["size"]["large_channel"] = 1
                    elif damage == "row":
                        out["size"]["tail_at_size_s"] += .1
                    elif damage == "chronology":
                        reads = capture["frame_clock"]["record"]["observations"]["gate"]
                        reads.insert(0, reads[-1])
                    else:
                        path = Path(rig.out, "16", capture["raw"]["local"])
                        truncated = path.read_bytes()[:-100]
                        new_evidence(path).write_bytes(truncated)
                    state, detail = self.replay(rig, out)
                    self.assertEqual(state, judge.NOT_YET, detail)
                    self.assertNotIn("stop to -40 dB", detail.split("; right: ")[0])
