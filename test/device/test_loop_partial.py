"""A later §4.2 measurement supersedes the previous row even if its next transfer stops."""

from array import array
from contextlib import ExitStack
import hashlib
import json
import math
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import Mock, patch
import wave

import judge
import norns
import rejudge
import rig
import section4
from test_rig_safety import inside_window


class LoopPartial(unittest.TestCase):
    def setUp(self):
        inside_window(self)
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name)
        self.r = rig.Rig("offline", tmp.name, results_path=str(self.folder / "RESULTS.md"))
        self.inside = {"onsets": 60, "tones": {"600": 60}, "inside": 1.0}
        self.escaped = {"onsets": 60, "tones": {"1200": 60}, "inside": 0.0}
        short = dict(self.inside, outside=0)
        previous = dict(forward=self.inside, reverse=self.inside, proof=self.escaped,
                        short=dict(forward=short, reverse=short), escape={"onsets": 60, "outside": 60})
        self.r.save_json("4", "loop-region", previous)
        self.r.verdict("4.2", *judge.loop_region(previous), evidence="4/loop-region.json")
        self.previous = previous

    def check_verdicts(self, wanted):
        for replay in (False, True):
            if replay:
                rejudge.rejudge(self.r, ["4.2"])
            row = self.r.read_json("verdicts.json", {})["4.2"]
            self.assertEqual(row["verdict"], wanted, row)

    def run_loop(self, record, *, restore=None, console=None, analyzer=None):
        def quiet(observation, *, preserve_faults):
            self.assertTrue(preserve_faults)
            if console:
                raise console
            return [], []

        with ExitStack() as stack:
            stack.enter_context(patch.multiple(section4, signals=lambda _: {"tones": "tones.wav"}, begin=lambda *_: {},
                                               load=lambda *args: [16.0], voice_plain=Mock(), sets=Mock(),
                                               end=Mock(side_effect=restore)))
            stack.enter_context(patch.object(section4.time, "sleep"))
            stack.enter_context(patch.multiple(self.r, listen=Mock(), report=Mock(),
                                               record_start=lambda seconds, name: {"seconds": seconds, "name": name, "channels": 1},
                                               record_finish=lambda h, section, keep: record(h["seconds"], h["name"], section, keep),
                                               quiet=Mock(side_effect=quiet)))
            stack.enter_context(patch.object(self.r.device, "lua_value", return_value=".25"))
            if analyzer:
                stack.enter_context(patch.object(section4, "onset_tones", analyzer))
            try:
                return section4.loop_region(self.r)
            finally:
                self.quiet_count = self.r.quiet.call_count

    def recording(self, frequency, stop=1):
        rate = 24000
        frames = array("h", (int(9000 * math.sin(2 * math.pi * frequency * i / rate))
                             if (i % 4320) < 1600 else 0 for i in range(int(7.5 * rate))))
        source_error = OSError("reverse transfer unavailable")
        files = []

        def record(seconds, name, section, keep):
            if len(files) == stop:
                raise source_error
            local = Path(self.r.evidence_path(section, name + ".wav"))
            with wave.open(str(local), "wb") as wav:
                wav.setparams((1, 2, rate, 0, "NONE", "not compressed"))
                wav.writeframes(frames[:round(seconds * rate)].tobytes())
            files.append(local)
            return str(local), {}

        return record, files, source_error

    def test_prior_pass_then_measured_failure_or_clean_partial_has_current_pcm_and_replay(self):
        for frequency, expected in ((1200, judge.FAILED), (600, judge.NOT_YET)):
            with self.subTest(frequency=frequency):
                record, files, source = self.recording(frequency)
                with self.assertRaises(OSError) as caught:
                    self.run_loop(record)
                self.assertIs(caught.exception, source)
                self.assertEqual(self.quiet_count, 1)
                self.check_verdicts(expected)
                out = self.r.read_json("4/loop-region.json", {})
                self.assertEqual(out["forward"]["tones"], {str(frequency): 33})
                self.assertNotIn("reverse", out)
                receipt = out["recordings"]["loop-forward"]
                self.assertEqual(self.folder / receipt["path"], files[0])
                self.assertEqual(receipt["sha256"], hashlib.sha256(files[0].read_bytes()).hexdigest())
                self.assertEqual(receipt["size"], files[0].stat().st_size)
        earlier = [json.loads(p.read_bytes()) for p in (self.folder / "4").glob("loop-region-*.json")]
        self.assertIn(self.previous, earlier)
        self.assertTrue(any(out.get("forward", {}).get("inside") == 0.0 for out in earlier))

    def test_public_replay_replaces_prior_pass_with_measured_quarter_despite_unread_sibling(self):
        record, _, error = self.recording(1200)
        with self.assertRaises(OSError) as caught:
            self.run_loop(record)
        self.assertIs(caught.exception, error)
        failed = self.r.read_json("4/loop-region.json", {})
        self.assertEqual(failed["forward"]["tones"], {"1200": 33})
        self.r.save_json("4", "loop-region", self.previous)
        rejudge.rejudge(self.r, ["4.2"])
        failed["reverse"] = {"onsets": None, "inside": None}
        self.r.save_json("4", "loop-region", failed)
        rejudge.rejudge(self.r, ["4.2"])
        row = self.r.read_json("verdicts.json", {})["4.2"]
        self.assertEqual(row["verdict"], judge.FAILED)
        self.assertIn("0 % of 33", row["what"])

    def test_malformed_quarters_short_and_escape_neither_pass_nor_hide_other_failures(self):
        for invalid in (None, [], "unknown", True, False, -1, 2.5, float("inf"), float("nan")):
            for name in ("forward", "reverse", "proof"):
                with self.subTest(name=name, invalid=invalid):
                    self.assertEqual(judge.loop_region(dict(self.previous, **{name: {"onsets": invalid, "inside": 0}}))[0],
                                     judge.NOT_YET)
            for arm in ("short", "escape"):
                damaged = {"onsets": 60, "outside": invalid}
                if arm == "short":
                    damaged = dict(self.previous["short"], reverse=damaged)
                data = dict(self.previous, **{arm: damaged})
                with self.subTest(arm=arm, invalid=invalid):
                    self.assertEqual(judge.loop_region(data)[0], judge.NOT_YET)
                    self.assertEqual(judge.loop_region(dict(data, forward=self.escaped))[0], judge.FAILED)
        for invalid in (True, "0", -0.1, 1.01, float("nan"), float("inf")):
            self.assertEqual(judge.loop_region(dict(self.previous, reverse={"onsets": 60, "inside": invalid}))[0],
                             judge.NOT_YET)
        for damaged in ({"onsets": 50, "outside": 51}, {"outside": 30}, {"onsets": -1, "outside": 0}):
            self.assertEqual(judge.loop_region(dict(self.previous, short=damaged))[0], judge.NOT_YET)
        self.assertEqual(judge.loop_region(dict(self.previous, short={"onsets": 20, "outside": 2}))[0], judge.FAILED)
        self.assertEqual(judge.loop_region(dict(self.previous, spill={"forward": {"600": None}, "reverse": []}))[0],
                         judge.PASSED)

    def test_exact_grain_counts_decide_a_rounded_quarter_or_blind_proof(self):
        for count, tagged in ((56, 53), (999, 949), (20, 19)):
            below = tagged / count < judge.LOOP_INSIDE
            row = {"onsets": count, "inside": 0.95, "tones": {"600": tagged, "other": count - tagged}}
            for name in ("forward", "reverse", "proof"):
                with self.subTest(name=name, tagged=tagged, count=count):
                    failed = below if name != "proof" else not below
                    self.assertEqual(judge.loop_region(dict(self.previous, **{name: row}))[0],
                                     judge.FAILED if failed else judge.PASSED)

        summary = {"onsets": 56, "inside": 0.95}
        self.assertEqual(judge.loop_region(dict(self.previous, forward=summary))[0], judge.PASSED)
        self.assertEqual(judge.loop_region(dict(self.previous, proof=summary))[0], judge.FAILED)

    def test_escape_series_and_legacy_totals(self):
        for count in (3, 6):
            rows = [self.escaped] * count
            archive = {"takes": rows, "onsets": 60 * count, "outside": 60 * count, "over": 0.04}
            self.assertEqual(judge.loop_region(dict(self.previous, escape=archive))[0], judge.PASSED)
            current = dict(archive, expected_takes=count)
            for malformed in (dict(current, takes=None), dict(current, takes=rows[:-1]),
                              dict(current, takes=[None, *rows[1:]]), dict(current, expected_takes=False),
                              dict(current, over="4%")):
                self.assertEqual(judge.loop_region(dict(self.previous, escape=malformed))[0], judge.NOT_YET)
                self.assertEqual(judge.loop_region(dict(self.previous, escape=malformed, reverse=self.escaped))[0],
                                 judge.FAILED)
            self.assertEqual(judge.loop_region(dict(self.previous, escape=dict(current, onsets=None)))[0], judge.PASSED)
        # A producer may retain only the region-tone count and the measured fraction.
        reduced = {"onsets": 60, "tones": {"600": 30}, "inside": 0.5}
        self.assertEqual(judge.loop_region(dict(self.previous, escape={"takes": [reduced] * 3}))[0], judge.PASSED)
        contradicted = dict(reduced, inside=1.0)
        self.assertEqual(judge.loop_region(dict(self.previous, escape={"takes": [contradicted] * 3}))[0],
                         judge.NOT_YET)
        for wrong in (dict(self.inside, tones={"unread": 60}), dict(self.inside, tones={"1200": 60}),
                      dict(self.inside, tones={"600": True, "other": 59})):
            candidate = {"onsets": 360, "outside": 0, "expected_takes": 6, "takes": [wrong] * 6}
            self.assertEqual(judge.loop_region(dict(self.previous, escape=candidate))[0], judge.NOT_YET)
            self.assertEqual(judge.loop_region(dict(self.previous, reverse=wrong))[0], judge.NOT_YET)
        blind = dict(takes=[self.inside] * 6, expected_takes=6)
        self.assertEqual(judge.loop_region(dict(self.previous, escape=blind))[0], judge.FAILED)

    def test_first_transfer_interrupted_retains_source_cleanup_and_listener_errors(self):
        source = KeyboardInterrupt()
        restore = OSError("parameters still pending")
        with self.assertRaises(KeyboardInterrupt) as caught:
            self.run_loop(Mock(side_effect=source), restore=restore, console=OSError("listener interrupted"))
        self.assertIs(caught.exception, source)
        self.assertIs(caught.exception.__cause__, restore)
        self.assertEqual(self.quiet_count, 1)
        self.check_verdicts(judge.NOT_YET)
        out = self.r.read_json("4/loop-region.json", {})
        self.assertEqual(out["acquisition_error"], "KeyboardInterrupt")
        self.assertEqual(out["restore_error"], "parameters still pending")
        self.assertEqual(out["console_error"], "listener interrupted")

    def test_partial_short_escape_is_a_failure_before_the_escape_control_starts(self):
        partial = dict(short={"forward": {"onsets": 23, "outside": 2}}, acquisition_error="transfer lost")
        self.assertEqual(judge.loop_region(partial)[0], judge.FAILED)

    def test_missing_short_measurement_does_not_hide_a_completed_blind_escape_control(self):
        partial = dict(escape={"onsets": 60, "outside": 0}, acquisition_error="transfer lost")
        self.assertEqual(judge.loop_region(partial)[0], judge.FAILED)

    def test_partial_escape_proof_and_clean_spill_interruption_remain_pending(self):
        ordinary = dict(self.previous, acquisition_error="next transfer interrupted")
        partial = dict(ordinary, escape={"expected_takes": 6, "takes": [self.inside],
                                        "onsets": 60, "outside": 0})
        self.assertEqual(judge.loop_region(partial)[0], judge.NOT_YET)
        self.assertEqual(judge.loop_region(ordinary)[0], judge.NOT_YET)
        self.assertEqual(judge.loop_region(dict(ordinary, forward=self.escaped))[0], judge.FAILED)

    def test_next_completed_pass_replaces_the_failed_run_without_removing_its_wav(self):
        first, retained, _ = self.recording(1200)
        with self.assertRaises(OSError):
            self.run_loop(first)
        self.check_verdicts(judge.FAILED)
        failed = self.r.read_json("4/loop-region.json", {})
        fingerprint = failed["recordings"]["loop-forward"]["sha256"]
        for keep in ("", "1"):
            with self.subTest(keep=keep), patch.dict(os.environ, RIG_KEEP_WAVS=keep):
                complete, files, _ = self.recording(600, stop=None)
                rows = [self.inside, self.inside, self.escaped, self.inside, self.inside]
                rows += [self.escaped] * section4.ESCAPE_TAKES
                with patch.object(section4, "tone_bands", return_value={"600": -23}):
                    self.run_loop(complete, analyzer=Mock(side_effect=[dict(row) for row in rows]))
                self.check_verdicts(judge.PASSED)
                out = self.r.read_json("4/loop-region.json", {})
                self.assertNotEqual(out["capture"], failed["capture"])
                self.assertEqual(self.r.read_json("runs.json", {})["4/loop-region.json"]["capture"], out["capture"])
                self.assertIn(failed, [json.loads(p.read_bytes()) for p in (self.folder / "4").glob("loop-region-*.json")])
                self.assertTrue(files)
                self.assertTrue(all(wav.exists() == bool(keep) for wav in files))
                self.assertEqual(hashlib.sha256(retained[0].read_bytes()).hexdigest(), fingerprint)

    def test_wav_fetched_before_analyzer_error_is_still_identified(self):
        read_error = ValueError("invalid audio during recorder summary")
        capture = {"capture": "a" * 32, "recordings": {}}
        local = Path(self.r.evidence_path("4", "loop-first-" + capture["capture"] + ".wav"))
        with local.open("xb") as stream:
            stream.write(b"source with unreadable samples")

        def finish(handle, *args, **kwargs):
            handle["fetched_wav"] = str(local)
            raise read_error

        with patch.multiple(self.r, record_start=Mock(return_value={}), record_finish=finish):
            with self.assertRaises(ValueError) as caught:
                section4.take(self.r, 6, "loop-first", capture)
        self.assertIs(caught.exception, read_error)
        self.assertFalse(capture["recordings"])
        self.assertEqual(capture["incomplete_recordings"]["loop-first"]["sha256"], hashlib.sha256(local.read_bytes()).hexdigest())

    def test_failed_signal_preparation_publishes_a_new_pending_capture_before_player_writes(self):
        with patch.object(section4, "signals", side_effect=OSError("signal staging unavailable")), \
             patch.object(section4, "begin") as begin, patch.object(self.r, "listen") as listen:
            with self.assertRaisesRegex(OSError, "signal staging unavailable"):
                section4.loop_region(self.r)
        begin.assert_not_called()
        listen.assert_not_called()
        self.check_verdicts(judge.NOT_YET)
        self.assertIn("signal staging unavailable", self.r.read_json("4/loop-region.json", {})["acquisition_error"])

    def test_quiet_retries_transient_stops_and_keeps_persistent_ownership(self):
        import norns

        matron, sclang = (Mock(port=port, path=str(self.folder / name)) for port, name in
                          ((norns.LUA_PORT, "matron.log"), (norns.SC_PORT, "sclang.log")))
        matron.stop.side_effect = [KeyboardInterrupt("closing matron"), OSError("still closing"), None]
        self.r.listeners = [matron, sclang]
        original = {}
        with self.assertRaisesRegex(KeyboardInterrupt, "closing matron"):
            self.r.quiet(original)
        self.assertEqual((matron.stop.call_count, sclang.stop.call_count), (2, 1))
        self.assertEqual(self.r.listeners, [matron])
        self.assertEqual(original["consoles"], [matron.path, sclang.path])
        with patch("consoles.Listener", side_effect=OSError("new listener unavailable")):
            with self.assertRaisesRegex(OSError, "new listener unavailable"):
                self.r.listen("4")
        self.assertEqual(matron.stop.call_count, 3)
        self.assertFalse(self.r.listeners)

    def test_listener_start_interrupt_outlives_its_independent_stop_errors(self):
        matron, sclang = Mock(), Mock()
        source = KeyboardInterrupt("starting sclang")
        sclang.start.side_effect = source
        matron.stop.side_effect = [OSError("stopping matron"), None]
        with patch("consoles.Listener", side_effect=[matron, sclang]), patch.object(section4, "signals", return_value={}):
            with self.assertRaises(KeyboardInterrupt) as caught:
                section4.loop_region(self.r)
        self.assertIs(caught.exception, source)
        self.assertEqual((matron.stop.call_count, sclang.stop.call_count), (2, 1))
        self.assertFalse(self.r.listeners)
        raw = self.r.read_json("4/loop-region.json", {})
        self.assertIn("starting sclang", raw["acquisition_error"])
        self.assertIn("stopping matron", raw["acquisition_error"])
        self.check_verdicts(judge.NOT_YET)

    def test_postfetch_cleanup_error_preserves_real_pcm_acoustic_outcome(self):
        for tone, wanted in ((1200, judge.FAILED), (600, judge.NOT_YET)):
            record, files, _ = self.recording(tone)
            source = OSError("device cleanup failed after the completed transfer")
            def finish(handle, section, keep):
                local, _ = record(handle["seconds"], handle["name"], section, keep)
                handle["fetched_wav"] = local
                raise source

            with patch.multiple(section4, signals=lambda _: {"tones": "tones.wav"}, begin=lambda *_: {}, end=Mock(),
                                load=lambda *a: [16], sets=Mock(), voice_plain=Mock()), \
                 patch.object(section4.time, "sleep"), \
                 patch.multiple(self.r, listen=Mock(), quiet=Mock(return_value=([], [])), report=Mock(),
                                record_start=lambda seconds, name: {"seconds": seconds, "name": name, "channels": 1},
                                record_finish=finish):
                with self.assertRaises(OSError) as caught:
                    section4.loop_region(self.r)
            self.assertIs(caught.exception, source)
            self.check_verdicts(wanted)
            out = self.r.read_json("4/loop-region.json", {})
            self.assertEqual(out["forward"]["tones"], {str(tone): 33})
            self.assertEqual(len(files), 1)

    def test_lost_fetch_reply_claims_only_the_full_current_wav(self):
        record, _, _ = self.recording(1200)
        reference, _ = record(7.5, "sample", "control", True)
        pcm = Path(reference).read_bytes()
        for damage in ("none", "missing", "short", "partial-frame", "wrong-channels"):
            with self.subTest(damage=damage):
                error = OSError("recorder transfer acknowledgment lost")
                capture = {"capture": "b" * 32, "recordings": {}}

                def fetch(remote, local):
                    if damage != "missing":
                        with Path(local).open("xb") as dest:
                            dest.write(pcm[:-1] if damage == "partial-frame" else pcm[:4096] if damage == "short" else pcm)
                    raise error

                handle = dict(process=Mock(), remote="owned.wav", name="loop-forward-" + capture["capture"],
                              seconds=7.5, channels=2 if damage == "wrong-channels" else 1)
                with patch.object(self.r, "record_start", return_value=handle), \
                     patch.object(self.r.device, "fetch", side_effect=fetch):
                    with self.assertRaises(OSError) as caught:
                        with section4.measured_take(self.r, 7.5, "loop-forward", capture) as (rate, channels, _):
                            capture["forward"] = section4.onset_tones(channels[0][int(1.5 * rate):], rate)
                self.assertIs(caught.exception, error)
                if damage == "none":
                    self.assertEqual(capture["forward"]["tones"], {"1200": 33})
                    self.assertEqual(capture["recordings"]["loop-forward"]["sha256"], hashlib.sha256(pcm).hexdigest())
                else:
                    self.assertNotIn("forward", capture)
                    self.assertFalse(capture["recordings"])

    def test_complete_reference_without_known_duration_requires_whole_interleaved_frames(self):
        record, _, _ = self.recording(600)
        path, _ = record(7.5, "reference", "control", True)
        import wavmeasure
        rate, channels = wavmeasure.read_wav(path, require_complete=True)
        self.assertEqual(len(channels[0]), round(rate * 7.5))
        with Path(path).open("r+b") as truncated:
            truncated.truncate(52)
        with self.assertRaises(ValueError):
            wavmeasure.read_wav(path, require_complete=True)

    def test_acknowledged_recording_must_cover_the_requested_channels_and_interval(self):
        import wavmeasure

        rate, seconds = 24000, 2
        for kind, actual_channels, length, code in (
                ("short-good-exit", 2, 1, 0), ("short-bad-exit", 2, 1, 1),
                ("mono", 1, 2, 0), ("bad-rate", 2, 2, 0), ("whole", 2, 2, 0), ("whole-bad-exit", 2, 2, 1)):
            with self.subTest(kind=kind):
                control = self.r.evidence_path("control", kind + ".wav")
                wavmeasure.write_wav(control, rate, [[0.25] * (length * rate)] * actual_channels)
                data = Path(control).read_bytes()
                if kind == "bad-rate":
                    data = data[:28] + (rate * 2).to_bytes(4, "little") + data[32:]
                capture = {"capture": "a" * 32, "recordings": {}}
                handle = dict(process=Mock(), remote="audio.wav", name=kind, seconds=seconds, channels=2, started=0)
                handle["process"].wait.return_value = code

                def fetch(remote, local):
                    with Path(local).open("xb") as out:
                        out.write(data)

                heard = []
                with patch.object(self.r, "record_start", return_value=handle), \
                     patch.object(self.r.device, "fetch", side_effect=fetch), patch.object(self.r.device, "ssh"):
                    try:
                        with section4.measured_take(self.r, seconds, kind, capture) as (actual_rate, channels, _):
                            heard.append((actual_rate, len(channels), len(channels[0])))
                    except (ValueError, norns.RigError):
                        self.assertNotEqual(kind, "whole")
                    else:
                        self.assertEqual(kind, "whole")
                if kind.startswith("whole"):
                    self.assertEqual(heard, [(rate, 2, rate * seconds)])
                    self.assertIn(kind, capture["recordings"])
                else:
                    self.assertFalse(heard)
                    self.assertNotIn(kind, capture["recordings"])
                    incomplete = capture["incomplete_recordings"][kind]
                    self.assertEqual((self.folder / incomplete["path"]).read_bytes(), data)
                    self.assertEqual(incomplete["sha256"], hashlib.sha256(data).hexdigest())

    def test_fractional_measurement_uses_whole_second_jack_take_and_only_its_requested_frames(self):
        import wavmeasure
        rate = 24000
        seconds = 2.5
        actual = self.r.evidence_path("control", "whole.wav")
        samples = [0.] * round(rate * seconds) + [.8] * (rate // 2)
        wavmeasure.write_wav(actual, rate, [samples, samples])
        handle = dict(process=Mock(), remote="audio.wav", name="whole", seconds=3, channels=2, started=0)
        handle["process"].wait.return_value = 0

        def fetch(remote, local):
            with Path(local).open("xb") as dest:
                dest.write(Path(actual).read_bytes())

        capture = {"capture": "c" * 32, "recordings": {}}
        with patch.object(self.r, "record_start", return_value=handle) as start, \
                patch.object(self.r.device, "fetch", side_effect=fetch), patch.object(self.r.device, "ssh"):
            with section4.measured_take(self.r, seconds, "whole", capture) as (hz, channels, summary):
                self.assertEqual((hz, len(channels[0]), max(channels[0])), (rate, round(rate * seconds), 0))
                self.assertEqual(summary["channels"][0]["peak_db"], wavmeasure.FLOOR_DB)
        start.assert_called_once_with(3, "whole-" + capture["capture"])
        self.assertEqual(capture["recordings"]["whole"]["sha256"], hashlib.sha256(Path(actual).read_bytes()).hexdigest())
