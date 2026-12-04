"""Section 12.2's identifiable source, audio checks and altered controls."""

import hashlib
import math
import tempfile
import unittest
import wave
from pathlib import Path
from rig import new_evidence


class SlicedAudio(unittest.TestCase):
    def test_source_has_eight_distinct_sustains_and_separate_attack_and_tail_tags(self):
        import sliced_audio as audio
        from wavmeasure import read_wav

        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder, "source.wav")
            receipt = audio.write_source(path)
            self.assertEqual(receipt["sha256"], hashlib.sha256(path.read_bytes()).hexdigest())
            with wave.open(str(path)) as source:
                self.assertEqual(
                    (source.getframerate(), source.getnchannels(), source.getnframes()), (48000, 2, 96000)
                )
            rate, channels = read_wav(str(path))
            self.assertEqual(len(set(audio.PITCHES)), 8)
            for i, pitch in enumerate(audio.PITCHES):
                for channel in channels:

                    def energy(hz, where):
                        start = i * 12000 + round(where * 12000)
                        block = channel[start : start + 480]
                        return abs(
                            sum(
                                x
                                * complex(
                                    math.cos(2 * math.pi * hz * k / rate),
                                    math.sin(2 * math.pi * hz * k / rate),
                                )
                                for k, x in enumerate(block)
                            )
                        ) / len(block)

                    self.assertGreater(energy(pitch, 0.45), 0.10)
                    self.assertGreater(energy(audio.ATTACK_HZ, 0.09), 5 * energy(audio.ATTACK_HZ, 0.45))
                    self.assertGreater(energy(audio.TAIL_HZ, 0.81), 5 * energy(audio.TAIL_HZ, 0.45))
            with self.assertRaises(FileExistsError):
                audio.write_source(path)

    def take(self, bpm, mode, changed=None):
        """Independent ideal playback at 12 kHz. Defects preserve the externally scheduled grid."""
        import sliced_audio as a

        rate = 12000
        beat = 30 / bpm
        first = 0.50
        count = 16
        # Include a full extra bar so a late start cannot be clipped out of the altered signal.
        samples = [0.0] * round((first + (count + 9) * beat) * rate)
        grid = [[(first + i * beat) * rate - 2, (first + i * beat) * rate + 2] for i in range(count + 1)]
        ratio = 0.75 if mode == "repitch" else 1.0
        for i in range(count):
            if i == 4 and changed == "missing":
                continue
            freq = a.PITCHES[(i + (1 if changed == "swap" and i == 4 else 0)) % 8]
            start = first + i * beat
            if changed == "drift":
                start += 0.004 * i
            if changed == "bar":
                start += 8 * beat
            actual_ratio = 1 if changed == "wrong pitch" else ratio
            offsets = [0, 0.50 * beat] if i == 4 and changed == "double" else [0]
            for extra in offsets:
                for k in range(round(beat * rate)):
                    x = k / (rate * beat)
                    if changed == "short" and i == 4 and x > 0.62:
                        break
                    phase = math.tau * k / rate * actual_ratio
                    val = 0.38 * math.sin(freq * phase)
                    if x < 0.215:
                        val += 0.22 * math.sin(a.ATTACK_HZ * phase)
                    if 0.72 < x < 0.98:
                        val += 0.22 * math.sin(a.TAIL_HZ * phase)
                    samples[round((start + extra) * rate) + k] += val * min(1.0, x * 300, (1 - x) * 300)
        return samples, rate, grid

    def test_engine_tags_survive_unqualified_physical_transfer(self):
        import sliced_link
        from types import SimpleNamespace

        samples, rate, grid = self.take(120, "stretch", changed="missing")
        track = SimpleNamespace(period=128, valid_from=0, first=0, last=len(samples)-1, start_frame=0)
        measured = sliced_link.physical_channel(samples, samples, rate, grid, track, "00" * 16, 0, "stretch", 120)
        self.assertEqual(measured["verdict"], "FAILED")
        self.assertEqual(measured["physical_verdict"], "NOT YET")
        self.assertEqual(len(measured["engine_acoustics"]["attack_frames"]), 15)
        self.assertIn("engine: entire engine recording contains 15 attacks for 16 steps", measured["problems"])
        self.assertEqual(measured["steps"], [])
        downstream = sliced_link.physical_channel(samples, samples, rate, grid, track, "00" * 16, 0, "stretch", 120,
                                                  physical_error="crone identity changed")
        self.assertEqual((downstream["verdict"], downstream["physical_verdict"]), ("FAILED", "NOT YET"))
        self.assertEqual(downstream["pending"], ["crone identity changed"])
        samples[0] = -1.
        clipped = sliced_link.physical_channel(samples, samples, rate, grid, track, "00" * 16, 0, "stretch", 120)
        self.assertEqual(clipped["verdict"], "NOT YET")

    def test_identifies_all_eighth_notes_without_fitting_the_audio_to_the_grid(self):
        import sliced_audio as a

        for bpm, mode in ((90, "stretch"), (120, "stretch"), (160, "stretch"), (90, "repitch")):
            args = self.take(bpm, mode)
            result = a.score_channel(*args, mode=mode, bpm=bpm)
            self.assertEqual(result["verdict"], "PASSED", (bpm, mode, result["problems"][:4]))
            self.assertEqual(len(result["steps"]), 16)
            for key in ("onset_error_ms", "dominant_hz", "tail_end_fraction"):
                self.assertIsNotNone(result["steps"][0][key])

    def test_rejects_missing_doubled_reordered_short_shifted_and_detuned_slices(self):
        import sliced_audio as a

        for defect in ("missing", "double", "swap", "short", "drift", "bar", "wrong pitch"):
            mode = "repitch" if defect == "wrong pitch" else "stretch"
            args = self.take(90, mode, defect)
            with self.subTest(defect=defect):
                result = a.score_channel(*args, mode=mode, bpm=90)
                self.assertEqual(result["verdict"], "FAILED", result)

    def test_missing_clock_bounds_cannot_establish_an_onset_match(self):
        import sliced_audio as a

        samples, rate, grid = self.take(90, "stretch")
        grid[4] = [grid[4][0] - rate * 0.03, grid[4][1] + rate * 0.03]
        self.assertEqual(a.score_channel(samples, rate, grid, mode="stretch", bpm=90)["verdict"], "NOT YET")

    def test_external_grid_uses_unique_witnessed_bar_and_all_sixty_seconds(self):
        import sliced_audio as a

        class Timeline:
            def host_presentation(self, frame):
                return frame * 1e6 / 48000, frame * 1e6 / 48000 + 40

            def device_frame_bounds(self, us, channel=0):
                return [us[0] * 0.048 - 1, us[1] * 0.048 + 1]

        for bpm in (90, 120, 160):
            period = 48000 * 60 / bpm
            clicks = [round(i * period) + 1200 for i in range(bpm * 2)]
            refs = {"click_frames": clicks, "accents": list(range(0, len(clicks), 4))}
            start = clicks[8] * 1e6 / 48000
            launch = dict(target=24, actual=24.001, host_us=[start - 4200, start + 5200])
            grid = a.score_grid(refs, Timeline(), launch, bpm, 0)
            self.assertEqual(len(grid), bpm * 2 + 1)
            self.assertAlmostEqual(sum(grid[0]) / 2, clicks[8], delta=3)
            for broken in (
                dict(launch, target=23),
                dict(launch, actual=28),
                dict(launch, host_us=[start + 60000, start + 60500]),
                dict(launch, host_us=[start - 2e6, start + 2e6]),
            ):
                with self.assertRaises(ValueError):
                    a.score_grid(refs, Timeline(), broken, bpm, 0)

    def test_render_replay_starts_at_scheduled_downbeat_and_rejects_changed_output(self):
        import json
        import sliced_audio as a
        import wavmeasure

        with tempfile.TemporaryDirectory() as td:
            folder = Path(td)
            signal, rate, grid = self.take(120, "stretch", "bar")
            path = new_evidence(folder / "stretch-120.wav")
            wavmeasure.write_wav(path, rate, [signal, signal])
            row = dict(
                mode="stretch",
                bpm=120,
                downbeat_frame=round(sum(grid[0]) / 2),
                bars=2,
                sample_rate=rate,
                wav_sha256=a.digest(path),
            )
            manifest = {"source_sha256": "x" * 64, "arms": {"stretch-120": row}}
            new_evidence(folder / "render.json").write_text(json.dumps(manifest))
            scored = a.measure_renders(folder)
            self.assertEqual(scored["arms"]["stretch-120"][0]["verdict"], "FAILED")
            path.write_bytes(b"changed")
            with self.assertRaisesRegex(ValueError, "hash"):
                a.measure_renders(folder)

    def test_final_eighth_keeps_a_second_attack_after_seventy_percent(self):
        import sliced_audio as a

        samples, rate, grid = self.take(120, "stretch")
        first, end = (round(sum(x) / 2) for x in grid[-2:])
        length = round(0.040 * rate)
        start = first + round(0.80 * (end - first))
        for i in range(length):
            samples[start + i] += samples[first + i]
        result = a.score_channel(samples, rate, grid, mode="stretch", bpm=120)
        self.assertEqual(result["verdict"], "FAILED")
        self.assertEqual(len(result["steps"][-1]["attack_frames"]), 2)

    def test_first_attack_of_the_following_eighth_is_allowed_in_the_handle(self):
        import sliced_audio as a

        samples, rate, grid = self.take(160, "stretch")
        first, end = (round(sum(x) / 2) for x in grid[-2:])
        for i in range(round(0.03 * rate)):
            samples[end + i] += samples[first + i]
        self.assertEqual(a.score_channel(samples, rate, grid, mode="stretch", bpm=160)["verdict"], "PASSED")
