#!/usr/bin/env python3
"""The device rig's own logic, tested with no device (Python's standard
library only): the WAV measures, the screenshot comparison, the result
file's form, the console scan and the start-up checks' parsing.

    python3 test/device/tests.py [-v]

test/unit/device_rig_test.lua runs it in the Lua suite. The fixtures are
built here (signals, images) or read from test/fixtures/device_rig/ (a real
device screenshot of MAIN and the repository's render of the same page,
issue #6's text). See docs/notes/test-harness/device-rig.md.
"""
from array import array
import copy
import json
import math
import os
import random
import shutil
import re
import sys
import struct
import tempfile
import time
import unittest

sys.dont_write_bytecode = True  # no __pycache__ beside the rig
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
FIXTURES = os.path.join(HERE, "..", "fixtures", "device_rig")

import consoles  # noqa: E402
import judge  # noqa: E402
import live_return  # noqa: E402
import late  # noqa: E402
import link_peer  # noqa: E402
import norns  # noqa: E402
import results  # noqa: E402
import screens  # noqa: E402
import section1388  # noqa: E402
import section1391  # noqa: E402
import section4  # noqa: E402
import section16  # noqa: E402
import section17  # noqa: E402
import section7  # noqa: E402
import section8  # noqa: E402
import sections  # noqa: E402
import startup  # noqa: E402
from test_variation_partial import VariationPartial  # noqa: E402
from test_reverb_raw import ReverbRaw  # noqa: E402
from test_large_reference import LargeReference  # noqa: E402
from test_tail_step import TailStep  # noqa: E402
from test_toggle_frames import ToggleFrames  # noqa: E402
from test_gate_interop import GateInterop  # noqa: E402
from test_freeze_partial import FreezePartial  # noqa: E402
from test_legacy_recurrences import LegacyRecurrences  # noqa: E402
from test_live_interrupt import LiveInterrupt  # noqa: E402
from test_loop_partial import LoopPartial  # noqa: E402
from test_reverb_snapshot import ReverbSnapshot  # noqa: E402
from test_rig_safety import (Acknowledged, DataWriters, MidnightWindow, RemovedOnEveryExit,  # noqa: E402
                              SetAsideWindow, TraceAfterReload, inside_window)
from test_link_entry import LinkEntry  # noqa: E402
from test_midi_alsa import Transport  # noqa: E402
from test_sliced_clock_owner import SlicedClockOwner  # noqa: E402
from test_sliced_audio import SlicedAudio  # noqa: E402
from test_sliced_link import SlicedLink  # noqa: E402
from test_sliced_link_fixture import SlicedLinkFixture, SlicedLinkEvidence  # noqa: E402
from test_sliced_link_render import TraceReceipts, SlicedRender  # noqa: E402
from test_sliced_link_time import TimeMath, TimelineControls, PrivateGraphs  # noqa: E402
from test_sliced_recorders import SlicedRecorders  # noqa: E402
from test_technique4 import Evidence, Provenance, Recovery, WheelReceipts  # noqa: E402
import trace1391  # noqa: E402
import wavmeasure as wm  # noqa: E402

RATE = 48000


def sine(freq, seconds, amp=0.5, rate=RATE, phase=0.0):
    return [amp * math.sin(2 * math.pi * freq * n / rate + phase) for n in range(int(seconds * rate))]


def noise(seconds, amp=0.1, seed=1, rate=RATE):
    rng = random.Random(seed)
    return [amp * rng.gauss(0, 1) for _ in range(int(seconds * rate))]


class WavFiles(unittest.TestCase):
    def test_a_written_wav_reads_back_at_each_depth(self):
        signal = sine(440, 0.1)
        for bits in (16, 24, 32):
            with tempfile.TemporaryDirectory() as folder:
                path = os.path.join(folder, "a.wav")
                wm.write_wav(path, RATE, [signal, [-x for x in signal]], bits=bits)
                rate, channels = wm.read_wav(path)
                self.assertEqual(rate, RATE)
                self.assertEqual(len(channels), 2)
                self.assertEqual(len(channels[0]), len(signal))
                worst = max(abs(a - b) for a, b in zip(channels[0], signal))
                self.assertLess(worst, 2.0 / (1 << (bits - 1)) + 1e-9, bits)
                self.assertAlmostEqual(channels[1][100], -channels[0][100], places=4)


class Levels(unittest.TestCase):
    def test_a_sine_measures_its_peak_rms_and_no_dc(self):
        stats = wm.stats(sine(1000, 1.0, amp=0.5))
        self.assertAlmostEqual(stats["peak"], 0.5, places=3)
        self.assertAlmostEqual(stats["rms_db"], wm.db(0.5 / math.sqrt(2)), places=1)
        self.assertAlmostEqual(stats["dc"], 0.0, places=4)

    def test_dc_is_found(self):
        stats = wm.stats([x + 0.1 for x in sine(1000, 0.5, amp=0.2)])
        self.assertAlmostEqual(stats["dc"], 0.1, places=3)

    def test_the_onset_is_where_sound_first_rises_over_the_level(self):
        samples = [0.0] * int(RATE * 1.3) + sine(440, 0.5, amp=0.1)
        self.assertAlmostEqual(wm.onset(samples, RATE), 1.3, delta=0.06)
        self.assertIsNone(wm.onset([0.0] * RATE, RATE))
        self.assertIsNone(wm.onset(sine(440, 0.5, amp=0.001), RATE))  # -63 dB stays under

    def test_silence_measures_minus_infinity_as_a_floor(self):
        self.assertEqual(wm.stats([0.0] * 1000)["rms_db"], wm.FLOOR_DB)

    def test_band_levels_put_a_tone_in_its_band(self):
        bands = wm.band_levels(sine(1000, 0.5), RATE, [(20, 200), (200, 2000), (2000, 8000)])
        self.assertGreater(bands[1], bands[0] + 40)
        self.assertGreater(bands[1], bands[2] + 40)


class Pitch(unittest.TestCase):
    def test_a_pitch_ratio_folds_a_harmonic_of_the_lowest_but_not_a_moving_pitch(self):
        # 4.1's spectral hold read on a rich tone: its loudest partial can be the second or third (out2,
        # 4/freeze-hold.json: 2104, 2092, 697, 2103 Hz in one hold; 1380 and 696 in another)
        self.assertAlmostEqual(wm.harmonic_ratio([2104.4, 2092.2, 697.0, 2103.3]), 1.0064, places=3)
        self.assertAlmostEqual(wm.harmonic_ratio([1380.0, 1383.7, 1375.9, 695.7]), 1.0114, places=3)
        self.assertAlmostEqual(wm.harmonic_ratio([400.0, 800.0, 1600.0]), 1.0, places=6)
        # a sweep's ring replayed: pitches that are no harmonic of the lowest still read moving
        self.assertAlmostEqual(wm.harmonic_ratio([375.0, 310.1, 445.0, 436.3]), 445.0 / 310.1, places=4)
        self.assertGreater(wm.harmonic_ratio([690.0, 560.0, 420.0, 330.0]), 2.0)
        self.assertEqual(wm.harmonic_ratio([]), 0.0)

    def test_the_dominant_frequency_of_a_tone_is_found_within_a_hertz(self):
        self.assertAlmostEqual(wm.dominant_frequency(sine(440, 1.0), RATE), 440, delta=1.0)
        self.assertAlmostEqual(wm.dominant_frequency(sine(479.0, 1.0), RATE), 479, delta=1.0)

    def chirps(self, low, high, seconds, count, rate=16000, reverse=False):
        out = []
        for _ in range(count):
            size = int(seconds * rate)
            phase, piece = 0.0, []
            for n in range(size):
                phase += 2 * math.pi * (low + (high - low) * n / size) / rate
                piece.append(0.5 * math.sin(phase))
            out += (piece[::-1] if reverse else piece) + [0.0] * (rate // 20)
        return out

    def test_frame_peaks_follow_a_chirp_and_say_which_way_it_runs(self):
        rate = 16000
        rising = wm.frame_peaks(self.chirps(500, 4000, 0.1, 4, rate), rate)
        self.assertGreater(len(rising), 20)
        self.assertGreater(wm.rising_fraction(rising), 0.9)
        falling = wm.frame_peaks(self.chirps(500, 4000, 0.1, 4, rate, reverse=True), rate)
        self.assertLess(wm.rising_fraction(falling), 0.1)
        # frames in the gaps are not voiced
        self.assertTrue(all(level > -60 for _, _, level in rising))

    def test_pitch_spread_and_scale_membership_from_frame_peaks(self):
        rate = 16000
        steady = wm.frame_peaks(sine(440, 0.5, rate=rate), rate)
        self.assertLess(wm.pitch_spread(steady), 0.1)
        # C major's A, C and E against an F sharp
        in_key = wm.frame_peaks(sine(440, 0.3, rate=rate) + sine(523.25, 0.3, rate=rate) + sine(659.26, 0.3, rate=rate), rate)
        self.assertGreater(wm.pitch_spread(in_key), 2)
        major = [0, 2, 4, 5, 7, 9, 11]
        self.assertGreater(wm.in_scale_fraction(in_key, 0, major), 0.95)
        off = wm.frame_peaks(sine(369.99, 0.5, rate=rate), rate)
        self.assertLess(wm.in_scale_fraction(off, 0, major), 0.05)

    def test_a_ringing_peak_stands_over_a_noise_tail_and_plain_noise_has_none(self):
        smooth = wm.tail_ringing(noise(1.0, seed=3), RATE)
        self.assertLess(smooth, 15)
        ringing = wm.tail_ringing([a + b for a, b in zip(noise(1.0, seed=3), sine(1000, 1.0, amp=0.05))], RATE)
        self.assertGreater(ringing, 15)

    def test_series_levels_tell_which_of_two_pitches_a_rich_tone_holds(self):
        rich = [a + b + c for a, b, c in zip(sine(220, 1.0, 0.2), sine(440, 1.0, 0.4), sine(660, 1.0, 0.2))]
        levels = wm.series_levels(rich, RATE, 220.0, 330.0)
        self.assertGreater(levels["f1_db"] - levels["f2_db"], 30)
        other = [a + b for a, b in zip(sine(330, 1.0, 0.2), sine(660, 1.0, 0.4))]
        levels = wm.series_levels(other, RATE, 220.0, 330.0)
        self.assertLess(levels["f1_db"] - levels["f2_db"], -30)

    def test_grain_onsets_are_the_first_voiced_frames_after_a_gap(self):
        rate = 16000
        gap = [0.0] * (rate // 10)
        signal = gap + sine(600, 0.05, rate=rate) + gap + sine(1200, 0.05, rate=rate) + gap
        onsets = wm.grain_onsets(wm.frame_peaks(signal, rate, size=256, hop_ms=5), hop_ms=5)
        self.assertEqual(len(onsets), 2)
        self.assertAlmostEqual(onsets[0][1], 600, delta=40)
        self.assertAlmostEqual(onsets[1][1], 1200, delta=60)

    def test_an_amplitude_modulation_line_is_found_at_its_rate_and_depth(self):
        rate = 8000
        steady = sine(440, 2.0, rate=rate)
        self.assertLess(wm.am_line(steady, rate)[0], -30)
        buzzing = [x * (1 + 0.2 * math.sin(2 * math.pi * 20 * n / rate)) for n, x in enumerate(steady)]
        depth, hz = wm.am_line(buzzing, rate)
        self.assertAlmostEqual(hz, 20, delta=1.0)
        self.assertAlmostEqual(depth, 20 * math.log10(0.2), delta=2.0)

    def test_a_buzz_is_a_line_inside_the_band_not_slow_movement_leaking_into_its_edge(self):
        # 4.1's spectral hold read -20.7 dB at the band's low edge (15.5 Hz) in every trial: a level moving
        # slower than the band leaks into its edge, and a buzz is a line, a peak inside the band
        # (a level that wanders, louder the slower, has no line: its strongest point stands little over the
        # modulation spectrum around it; a 10 % buzz at 40 Hz stands well over it)
        import random
        rate, rng, level, wander = 8000, random.Random(7), 0.0, []
        for _ in range(int(2.0 * rate)):
            level += (rng.uniform(-1, 1) - level * 0.002) * 0.02
            wander.append(1 + 0.3 * max(-1.0, min(1.0, level)))
        steady = sine(440, 2.0, rate=rate)
        moving = [x * w for x, w in zip(steady, wander)]
        self.assertLessEqual(wm.am_line(moving, rate)[1], 17.0)  # the band's maximum: at its low edge
        quiet, _ = wm.am_prominence(moving, rate)
        self.assertLess(quiet, 10.0)
        buzzing = [x * (1 + 0.1 * math.sin(2 * math.pi * 40 * n / rate)) for n, x in enumerate(moving)]
        prominence, hz = wm.am_prominence(buzzing, rate)
        self.assertAlmostEqual(hz, 40, delta=1.0)
        self.assertGreater(prominence, quiet + 10)
        self.assertEqual(wm.am_prominence([0.0] * 100, rate)[0], 0.0)

    def test_a_tone_played_at_the_wrong_rate_reads_wrong(self):
        # a 44.1 kHz file's 440 Hz read as 48 kHz plays at 479 Hz
        self.assertGreater(abs(wm.dominant_frequency(sine(440 * 48000 / 44100, 1.0), RATE) - 440), 30)


class Dropouts(unittest.TestCase):
    def test_a_clean_tone_has_no_dropout(self):
        self.assertEqual(wm.dropouts(sine(220, 1.0), RATE), [])

    def test_a_muted_gap_inside_sound_is_a_dropout(self):
        signal = sine(220, 1.0)
        for n in range(24000, 24000 + 960):  # 20 ms of zeros
            signal[n] = 0.0
        found = wm.dropouts(signal, RATE)
        self.assertEqual(len(found), 1)
        self.assertAlmostEqual(found[0][0], 0.5, delta=0.01)
        self.assertAlmostEqual(found[0][1], 0.02, delta=0.01)

    def test_a_fade_to_silence_at_the_end_is_no_dropout(self):
        signal = sine(220, 0.5) + [0.0] * 24000
        self.assertEqual(wm.dropouts(signal, RATE), [])

    def test_a_muted_voice_reads_silent(self):
        self.assertTrue(wm.is_silent([0.00003 * ((-1) ** n) for n in range(48000)]))
        self.assertFalse(wm.is_silent(sine(220, 1.0, amp=0.01)))

    def test_one_jack_period_of_exact_zeros_inside_sound_is_found(self):
        signal = sine(220, 1.0, amp=0.3)
        for n in range(30000, 30128):  # 128 frames: 2.7 ms, under one 5 ms window
            signal[n] = 0.0
        self.assertEqual(wm.dropouts(signal, RATE), [])  # the window detector misses it
        found = wm.zero_runs(signal, RATE)
        self.assertEqual(len(found), 1)
        self.assertAlmostEqual(found[0][0], 30000 / RATE, delta=0.0005)
        self.assertAlmostEqual(found[0][1], 128 / RATE, delta=0.0001)

    def test_a_sine_s_zero_crossings_and_leading_silence_are_no_zero_run(self):
        self.assertEqual(wm.zero_runs([0.0] * 4800 + sine(220, 1.0) + [0.0] * 4800, RATE), [])

    def test_a_gap_in_quiet_material_is_found_relative_to_the_passage(self):
        signal = noise(1.0, amp=0.03, seed=3)  # about -30 dB, under the absolute context
        for n in range(24000, 24000 + 960):
            signal[n] = 0.0
        found = wm.dropouts(signal, RATE, relative=True)
        self.assertEqual(len(found), 1)
        self.assertAlmostEqual(found[0][0], 0.5, delta=0.01)

    def test_a_passage_too_quiet_to_judge_says_so(self):
        summary = wm.analyze([sine(220, 1.0, amp=0.0005)] * 2, RATE)
        self.assertFalse(summary["channels"][0]["dropouts_measurable"])


class Clicks(unittest.TestCase):
    def test_a_clean_tone_and_noise_have_no_click(self):
        self.assertEqual(wm.clicks(sine(440, 1.0), RATE), [])
        self.assertEqual(wm.clicks(sine(3000, 1.0, amp=0.9), RATE), [])
        self.assertEqual(wm.clicks(noise(1.0, amp=0.1), RATE), [])

    def test_an_injected_click_is_found_where_it_is(self):
        signal = sine(220, 1.0, amp=0.2)
        signal[30000] += 0.3
        found = wm.clicks(signal, RATE)
        self.assertEqual(len(found), 1)
        self.assertAlmostEqual(found[0][0], 30000 / RATE, delta=0.002)

    def test_a_step_in_a_quiet_tone_is_a_click(self):
        signal = sine(110, 1.0, amp=0.05)
        for n in range(20000, 48000):
            signal[n] += 0.1
        self.assertEqual(len(wm.clicks(signal, RATE)), 1)

    def test_a_small_step_in_quiet_ambient_material_is_a_click(self):
        signal = sine(110, 1.0, amp=0.03)  # -33 dB RMS, a still scene's level
        for n in range(20000, 48000):
            signal[n] += 0.008  # -42 dBFS: under the absolute 0.01
        self.assertEqual(len(wm.clicks(signal, RATE)), 1)

    def test_quiet_noise_has_no_click_at_the_relative_threshold(self):
        self.assertEqual(wm.clicks(noise(1.0, amp=0.02, seed=5), RATE), [])


class Clipping(unittest.TestCase):
    def test_flat_tops_are_counted(self):
        signal = [max(-0.8, min(0.8, x)) for x in sine(100, 0.5, amp=1.2)]
        self.assertGreater(wm.flat_tops(signal, level=0.79)["runs"], 10)

    def test_a_sine_under_the_ceiling_has_none(self):
        self.assertEqual(wm.flat_tops(sine(100, 0.5, amp=0.7), level=0.79)["runs"], 0)

    def test_the_master_limiter_holding_its_ceiling_is_seen_by_default(self):
        held = [max(-0.95, min(0.95, x)) for x in sine(100, 0.5, amp=1.3)]  # Limiter.ar(sig, 0.95)
        self.assertGreater(wm.flat_tops(held)["runs"], 10)
        self.assertGreater(wm.analyze([held, held], RATE)["channels"][0]["flat_tops"]["runs"], 10)
        self.assertEqual(wm.flat_tops(sine(100, 0.5, amp=0.9))["runs"], 0)


class Holds(unittest.TestCase):
    def test_a_steady_sound_holds(self):
        signal = [a + b for a, b in zip(sine(300, 6.0, amp=0.2), sine(1700, 6.0, amp=0.05))]
        drift = wm.spectral_drift(signal, RATE, window_s=1.0)
        self.assertLess(drift["max_band_db"], 1.0)
        self.assertLess(abs(drift["level_change_db"]), 0.5)

    def test_a_fading_sound_does_not_hold(self):
        signal = [x * (1 - n / (6 * RATE)) for n, x in enumerate(sine(300, 6.0, amp=0.3))]
        drift = wm.spectral_drift(signal, RATE, window_s=1.0)
        self.assertLess(drift["level_change_db"], -6)

    def test_a_brightening_sound_does_not_hold(self):
        low, high = sine(300, 6.0, amp=0.2), sine(4000, 6.0, amp=0.2)
        signal = [a + b * (n / (6 * RATE)) for n, (a, b) in enumerate(zip(low, high))]
        self.assertGreater(wm.spectral_drift(signal, RATE, window_s=1.0)["max_band_db"], 6)


class Tails(unittest.TestCase):
    def test_a_ringing_tail_decays_and_a_cut_tail_is_cut(self):
        tone = sine(400, 1.0, amp=0.5)
        rung = [x * math.exp(-n / (0.3 * RATE)) for n, x in enumerate(sine(400, 2.0, amp=0.5))]
        ringing = wm.tail(tone + rung, RATE, 1.0)
        self.assertFalse(ringing["cut"])
        self.assertGreater(ringing["seconds_to_minus_40_db"], 0.5)
        cut = wm.tail(tone + [0.0] * RATE, RATE, 1.0)
        self.assertTrue(cut["cut"])


class Analyze(unittest.TestCase):
    def test_the_summary_names_each_finding(self):
        signal = sine(220, 2.0, amp=0.3)
        signal[50000] += 0.5
        for n in range(70000, 71000):
            signal[n] = 0.0
        summary = wm.analyze([signal, signal], RATE)
        self.assertEqual(len(summary["channels"]), 2)
        # the injected click, and the gap's two edges (a dropout clicks)
        times = [t for t, _ in summary["channels"][0]["clicks"]]
        self.assertEqual(len(times), 3, times)
        self.assertAlmostEqual(times[0], 50000 / RATE, delta=0.002)
        self.assertAlmostEqual(times[1], 70000 / RATE, delta=0.002)
        self.assertAlmostEqual(times[2], 71000 / RATE, delta=0.002)
        self.assertEqual(len(summary["channels"][0]["dropouts"]), 1)
        self.assertFalse(summary["clean"])
        self.assertTrue(wm.analyze([sine(220, 2.0, amp=0.3)] * 2, RATE)["clean"])

    def test_a_dead_channel_beside_a_sounding_one_is_not_clean(self):
        summary = wm.analyze([sine(220, 1.0, amp=0.3), [0.0] * RATE], RATE)
        self.assertFalse(summary["clean"])
        self.assertIn("dead channel", summary["problems"])

    def test_jack_rec_s_late_port_is_no_click(self):
        # jack_rec can join its second port a period late: that channel opens
        # with 128 exact zeros, then sound (17/tide-s3-still.wav, channel 2)
        late = [0.0] * 128 + sine(220, 1.0, amp=0.3)[128:]
        late[24000] += 0.3  # a real click later on
        summary = wm.analyze([sine(220, 1.0, amp=0.3), late], RATE)
        self.assertEqual(summary["channels"][1]["lead_zeros"], 128)
        self.assertEqual([round(t, 2) for t, _ in summary["channels"][1]["clicks"]], [0.5])
        self.assertEqual(summary["channels"][0]["lead_zeros"], 0)

    def test_a_fade_in_quantized_to_16_bits_is_no_zero_run(self):
        # jack_rec writes 16 bits: a fade from silence under one step (3e-5)
        # reads as runs of exact zeros among single steps (17.1's first rerun)
        step = 1.0 / 32768
        tone = sine(220, 0.5, amp=1.0)
        fade = [round(tone[n] * (n / 24000.0) ** 6 * 0.3 / step) * step for n in range(24000)]
        self.assertGreater(sum(1 for x in fade[:12000] if x != 0.0), 0)  # single steps among the zeros
        self.assertEqual(wm.zero_runs(fade + sine(220, 0.5, amp=0.3), RATE), [])
        # a dropped period inside sound is still one, even in a quiet passage
        quiet = sine(220, 1.0, amp=0.01)
        for n in range(20000, 20128):
            quiet[n] = 0.0
        self.assertEqual(len(wm.zero_runs(quiet, RATE)), 1)

    def test_a_zero_run_makes_a_recording_unclean(self):
        signal = sine(220, 1.0, amp=0.3)
        for n in range(30000, 30064):
            signal[n] = 0.0
        summary = wm.analyze([signal, sine(220, 1.0, amp=0.3)], RATE)
        self.assertEqual(len(summary["channels"][0]["zero_runs"]), 1)
        self.assertFalse(summary["clean"])


def blank():
    return [[0] * screens.WIDTH for _ in range(screens.HEIGHT)]


def device_and_render():
    device = screens.from_device(screens.read_png(os.path.join(FIXTURES, "device-main.png")))
    render = screens.from_render(screens.read_png(os.path.join(FIXTURES, "render-main.png")))
    with open(os.path.join(FIXTURES, "render-main.json")) as handle:
        calls = json.load(handle)
    return device, render, calls


class Screens(unittest.TestCase):
    def test_a_png_round_trips(self):
        image = [[(x * y) % 16 for x in range(128)] for y in range(64)]
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "a.png")
            screens.write_png(path, screens.scale(image, 4))
            self.assertEqual(screens.from_render(screens.read_png(path)), image)

    def test_the_fixtures_read_as_levels(self):
        device, render, _ = device_and_render()
        self.assertEqual((len(device), len(device[0])), (64, 128))
        self.assertEqual((len(render), len(render[0])), (64, 128))
        self.assertEqual(max(max(row) for row in device), 15)

    def test_an_image_matches_itself(self):
        _, render, calls = device_and_render()
        self.assertEqual(screens.compare(render, render, calls)["unexplained"], [])

    def test_the_known_offsets_are_allowed_and_the_width_fault_is_named(self):
        device, render, calls = device_and_render()
        result = screens.compare(device, render, calls)
        # MAIN's divider (#1380) and the right-aligned values (#1377's 1 px)
        # are explained; the extra glyph after RESONAT is #1377's cut
        self.assertGreater(result["explained_pixels"], 0)
        self.assertEqual(len(result["unexplained"]), 1, result["unexplained"])
        region = result["unexplained"][0]
        self.assertEqual(region["known"], "#1377")
        self.assertTrue(95 <= region["box"][0] <= 100, region)  # the O of RESONATO
        self.assertTrue(12 <= region["box"][1] <= 17, region)

    def test_a_wrong_block_is_flagged(self):
        device, render, calls = device_and_render()
        for y in range(52, 56):
            for x in range(100, 106):
                device[y][x] = 15
        regions = screens.compare(device, render, calls)["unexplained"]
        self.assertEqual(len(regions), 2, regions)
        flagged = [r for r in regions if r["known"] is None]
        self.assertEqual(len(flagged), 1)
        self.assertEqual(flagged[0]["box"], [100, 52, 105, 55])

    def test_a_missing_line_is_flagged(self):
        device, render, calls = device_and_render()
        self.assertEqual([device[y][61] for y in (10, 30, 51)], [1, 1, 1])  # MAIN's divider, 1 px left (#1380)
        for y in range(10, 52):
            device[y][61] = 0
        flagged = [r for r in screens.compare(device, render, calls)["unexplained"] if r["known"] is None]
        self.assertEqual(len(flagged), 1, flagged)
        self.assertEqual(flagged[0]["box"][0], 62)

    def test_an_outlined_rect_at_the_left_edge_losing_its_side_is_the_known_offset(self):
        # SCENES' cursor box at x 0: the device strokes it a pixel up and
        # left (#1380), so its left side falls off the screen
        render = blank()
        device = blank()
        for x in range(0, 18):
            render[9][x], render[17][x] = 15, 15
            device[8][x], device[16][x] = 15, 15
        for y in range(9, 18):
            render[y][0], render[y][17] = 15, 15
            device[y - 1][16] = 15
        calls = {"texts": [], "lines": [], "rects": [{"x": 0, "y": 9, "w": 18, "h": 9, "filled": False, "level": 15}]}
        result = screens.compare(device, render, calls)
        self.assertEqual(result["flagged"], [])
        self.assertEqual([r["known"] for r in result["unexplained"]], ["#1380"])
        # the same side lost from a rect away from the edge is flagged
        calls["rects"][0]["x"] = 1
        self.assertEqual(len(screens.compare(device, render, calls)["flagged"]), 1)

    def stroked_box(self, image, x0, y0, x1, y1):
        for x in range(x0, x1 + 1):
            image[y0][x], image[y1][x] = 15, 15
        for y in range(y0, y1 + 1):
            image[y][x0], image[y][x1] = 15, 15

    def test_a_stroke_moved_up_and_left_is_explained_but_down_or_right_is_flagged(self):
        calls = {"texts": [], "lines": [], "rects": [{"x": 40, "y": 20, "w": 10, "h": 8, "filled": False, "level": 15}]}
        render = blank()
        self.stroked_box(render, 40, 20, 49, 27)
        for dx, dy, flagged in ((-1, -1, 0), (-1, 0, 0), (0, -1, 0), (1, 0, 1), (0, 1, 1), (1, 1, 1)):
            device = blank()
            self.stroked_box(device, 40 + dx, 20 + dy, 49 + dx, 27 + dy)
            result = screens.compare(device, render, calls)
            self.assertEqual(len(result["flagged"]) > 0, bool(flagged), (dx, dy, result["flagged"]))

    def test_text_moved_a_pixel_down_is_flagged(self):
        device, render, calls = device_and_render()
        # 'MAIN' at (0, 8): moved a pixel down on the device
        moved = [row[:] for row in device]
        for y in range(7, 0, -1):
            for x in range(0, 24):
                moved[y + 1][x] = device[y][x]
        for x in range(0, 24):
            moved[1][x] = 0
        flagged = screens.compare(moved, render, calls)["flagged"]
        self.assertTrue(any(r["box"][0] < 24 and r["box"][1] <= 8 for r in flagged), flagged)

    def test_a_region_wider_than_a_glyph_after_left_text_is_no_width_fault(self):
        device, render, calls = device_and_render()
        base = screens.compare(device, render, calls)["unexplained"][0]["box"]  # the O of RESONATO
        wide = [row[:] for row in device]
        for x in range(base[0], base[0] + 14):
            for y in range(base[1], base[3] + 1):
                wide[y][x] = 15
        regions = screens.compare(wide, render, calls)["unexplained"]
        self.assertTrue(any(r["known"] is None and r["box"][2] - r["box"][0] >= 6 for r in regions), regions)


class Results(unittest.TestCase):
    def items(self):
        with open(os.path.join(FIXTURES, "issue6.md"), encoding="utf-8") as handle:
            return results.open_items(handle.read())

    def test_every_open_item_of_the_issue_is_listed_with_its_section(self):
        items = self.items()
        self.assertEqual(len(items), 146)
        self.assertEqual(items[0]["id"], "3.1")
        self.assertEqual(items[-1]["id"], "17.10")
        self.assertTrue(all(item["section"] not in (1, 2) for item in items))
        self.assertIn("saving buf", items[0]["text"])

    def test_the_table_has_a_row_for_every_item_and_marks_the_unrun(self):
        items = self.items()
        verdicts = {"3.1": {"verdict": "PASSED", "what": "saw `saved buf 1`", "evidence": "s3/shot.png"}}
        text = results.render(items, verdicts)
        rows = [line for line in text.splitlines() if re.match(r"^\| \d+\.\d+ \|", line)]
        self.assertEqual(len(rows), 146)
        self.assertIn("| 3.1 |", text)
        self.assertIn("PASSED", text)
        self.assertEqual(sum(1 for row in rows if "| NOT YET |" in row), 145)

    def test_a_verdict_outside_the_four_is_refused(self):
        with self.assertRaises(ValueError):
            results.render(self.items(), {"3.1": {"verdict": "OK", "what": "", "evidence": ""}})

    def test_a_verdict_for_no_item_is_refused(self):
        with self.assertRaises(ValueError):
            results.render(self.items(), {"99.1": {"verdict": "PASSED", "what": "", "evidence": ""}})

    def test_the_counts_go_by_section(self):
        counts = results.counts(self.items(), {"3.1": {"verdict": "PASSED"}, "3.2": {"verdict": "FAILED"},
                                               "6.1": {"verdict": "PROXY"}})
        self.assertEqual(counts[3]["PASSED"], 1)
        self.assertEqual(counts[3]["FAILED"], 1)
        self.assertEqual(counts[6]["PROXY"], 1)
        self.assertEqual(counts[17]["NOT YET"], 10)

    def test_a_hand_verdict_shows_as_an_override_with_its_reason(self):
        verdicts = {"6.1": {"verdict": "PASSED", "what": "sclang kept its PID", "evidence": "6/soak.json",
                            "override": "the soak failed only on F4's /n_set lines"}}
        text = results.render(self.items(), verdicts)
        self.assertIn("| 6.1 |", text)
        self.assertIn("PASSED (override: the soak failed only on F4's /n_set lines)", text)

    def test_a_computed_verdict_shows_plain(self):
        text = results.render(self.items(), {"3.1": {"verdict": "PASSED", "what": "w", "evidence": "e"}})
        self.assertNotIn("override", text)

    def test_a_half_done_item_stays_not_yet_with_its_figures(self):
        verdicts = {"3.3": {"verdict": "NOT YET", "what": "encoders: 9 of 9 turns moved; MIDI: phase 3",
                            "evidence": "3/long-save.json"}}
        text = results.render(self.items(), verdicts)
        self.assertIn("| NOT YET | encoders: 9 of 9 turns moved; MIDI: phase 3 |", text)
        self.assertEqual(results.counts(self.items(), verdicts)[3]["NOT YET"], 4)

    def test_a_check_outside_the_issue_has_a_row_of_its_own_and_no_count(self):
        verdicts = {"#1381": {"verdict": "PASSED", "what": "three restarts up", "evidence": "1381/"}}
        text = results.render(self.items(), verdicts)
        self.assertIn("| #1381 | PASSED | three restarts up | 1381/ |", text)
        self.assertEqual(results.counts(self.items(), verdicts)[17]["NOT YET"], 10)

    def test_recurrences_of_filed_findings_are_counted_with_their_evidence(self):
        recurrences = {"#1386": [{"at": "02:03", "what": "voice 6's stage missing", "evidence": "6/a.txt"},
                                 {"at": "04:10", "what": "voice 2's stage missing", "evidence": "8/b.txt"}],
                       "#1387": [{"at": "03:00", "what": "no engine", "evidence": "4/c.txt"}]}
        text = results.render(self.items(), {}, recurrences)
        self.assertIn("| #1386 | 2 |", text)
        self.assertIn("| #1387 | 1 |", text)
        self.assertIn("| #1386 | 04:10 | voice 2's stage missing | 8/b.txt |", text)

    def test_a_failure_only_under_the_proxy_has_its_own_count_never_a_failure_of_the_device(self):
        items = self.items()
        verdicts = {"3.1": {"verdict": "FAILED", "what": "fails under the proxy: 9 xruns", "proxy_only": True},
                    "3.2": {"verdict": "FAILED", "what": "a real fault"}}
        row = results.counts(items, verdicts)[3]
        self.assertEqual(row["FAILED"], 1)
        self.assertEqual(row[results.UNDER_PROXY], 1)
        text = results.render(items, verdicts)
        self.assertIn("| Section | PASSED | FAILED | %s | PROXY | NOT DONE | NOT YET |" % results.UNDER_PROXY, text)
        self.assertIn("| 3.1 |", text)
        self.assertIn("| %s |" % results.UNDER_PROXY, text.split("| 3.1 |")[1].split("\n")[0])

    def test_a_rig_verdict_that_fails_under_the_proxy_is_marked(self):
        import rig as rigmod
        with tempfile.TemporaryDirectory() as folder:
            r = rigmod.Rig("device.invalid", folder, results_path=os.path.join(folder, "R.md"))
            r.counting = lambda: {"sclang_received": 90, "lua_sent": 100}  # a prefix must not hide the mark
            r.verdict("7.2", "FAILED", judge.UNDER_PROXY + ": 753 xruns", "7/a.json")
            r.verdict("7.3", "FAILED", "voices silent", "7/b.json")
            verdicts = r.read_json("verdicts.json", {})
            self.assertTrue(verdicts["7.2"].get("proxy_only"))
            self.assertFalse(verdicts["7.3"].get("proxy_only"))

    def test_a_recurrence_of_no_filed_finding_is_refused(self):
        with self.assertRaises(ValueError):
            results.render(self.items(), {}, {"1386": [{"at": "", "what": "", "evidence": ""}]})


def observed_consoles(windows=1):
    return [{"start": 10.0, "end": 20.0, "matron": "observed", "sclang": "observed"} for _ in range(windows)]


class Consoles(unittest.TestCase):
    def test_console_window_covers_both_connected_repls_through_the_reload(self):
        import rig as rigmod
        from unittest.mock import Mock, patch
        before, after = 12, 18
        data = {"before": {"6": "loaded", "7": "loaded"}, "after": {"6": "loaded", "7": "loaded"},
                "seconds_before": {"6": 10, "7": 20}, "seconds_after": {"6": 10, "7": 20},
                "setup_texts": ["buffers: 2 restored"]}
        for gap in (None, "matron", "sclang", "both", "reconnected", "ended early", "fault in gap"):
            with self.subTest(gap=gap), tempfile.TemporaryDirectory() as folder:
                r = rigmod.Rig.__new__(rigmod.Rig)
                r.out, r.host, r.listeners, r.saw_1386 = folder, "pi", [], False
                r.console_start = before
                for name, port in (("matron", 5555), ("sclang", 5556)):
                    lines = ["10.0 rig-console: listening to pi:%d" % port]
                    if gap in (name, "both"):
                        lines = ["10.0 rig-console: cannot connect to pi:%d (refused)" % port]
                    if name == "sclang" and gap in ("reconnected", "fault in gap"):
                        lines += ["13.0 rig-console: lost pi:5556 (closed)", "14.0 rig-console: listening to pi:5556"]
                    if name == "sclang" and gap == "fault in gap":
                        lines += ["15.0 ERROR: measured failure"]
                    if gap != "ended early" or name != "matron":
                        lines += ["19.0 rig-console: drained", "19.0 rig-console: stopped"]
                    path = os.path.join(folder, name + "-1.txt")
                    with open(path, "w") as handle:
                        handle.write("\n".join(lines) + "\n")
                    r.listeners.append(Mock(path=path, port=port))
                out = dict(data)
                with patch.object(rigmod.time, "time", return_value=after):
                    out["consoles"], out["faults"] = r.quiet(out)
                verdict, what = judge.restored(out)
                self.assertEqual(verdict, judge.PASSED if gap is None else
                                 judge.FAILED if gap == "fault in gap" else judge.NOT_YET, what)
                self.assertIn("7: 20 s", what)
                if gap:
                    damaged = dict(out, seconds_after={"6": 8, "7": 20})
                    self.assertEqual(judge.restored(damaged)[0], judge.FAILED)
                    self.assertIn("coverage", what)
                    self.assertNotIn("console faults: none", what)
                self.assertEqual(out["console_coverage"][0]["end"], after)
        self.assertEqual(judge.restored(dict(data, faults=[]))[0], judge.NOT_YET)

    def test_an_unobserved_stream_keeps_independent_measurements(self):
        coverage = observed_consoles()
        coverage[0]["matron"] = "connection changed during the window"
        pitch = {"tone44": {"dominant_hz": 440}, "faults": [], "console_coverage": coverage}
        self.assertEqual(judge.pitch(pitch)[0], judge.NOT_YET)
        self.assertEqual(judge.pitch(dict(pitch, tone44={"dominant_hz": 479}))[0], judge.FAILED)
        self.assertNotIn("console faults: none", judge.pitch(pitch)[1])
        summary = {"minutes": 30, "pids": {"sclang": ["2", "3"]}, "faults": [], "console_coverage": coverage}
        self.assertEqual(judge.soak_crash(summary)[0], judge.FAILED)
        matron = judge.console_gaps(summary, names=("matron",))
        self.assertEqual(judge.reload_errors([], 4, matron)[0], judge.NOT_YET)
        self.assertEqual(judge.reload_errors([("lua error", "x.lua:3: failure")], 4, matron)[0], judge.FAILED)

    def test_console_verdict_follows_lines_across_messages(self):
        import io
        import socket
        from unittest.mock import patch

        error = "ERROR: synth initialization failed"
        cases = [
            ([error.encode() + b"\n"], [error], judge.FAILED),
            ([b"ER", b"ROR: synth initialization failed\n"], [error], judge.FAILED),
            ([b"ER", b"ROR: synth initialization failed"], [error], judge.FAILED),
            ([b"starting ", b"engine\n"], ["starting engine"], judge.PASSED),
            ([b"starting\nready\n", b"caf\xc3", b"\xa9\r", b"\n"],
             ["starting", "ready", "café"], judge.PASSED),
        ]
        for messages, expected, verdict in cases:
            with self.subTest(messages=messages), io.StringIO() as log:
                listener = consoles.Listener("pi", 5556, "")
                with patch.object(consoles.time, "time", return_value=1):
                    listener.write(log, "rig-console: listening to pi:5556")
                client, peer = socket.socketpair()
                with client, peer, patch.object(consoles.time, "time", return_value=4), \
                     patch.object(consoles.os, "urandom", side_effect=lambda size: b"x" * size):
                    for message in messages:
                        consoles.repl.send_frame(peer, consoles.repl.OPCODE_TEXT, message)
                    consoles.repl.send_frame(peer, consoles.repl.OPCODE_PONG, b"x" * 16)
                    listener.stopped.set()
                    listener.read_until_stopped(client, consoles.FrameReader(client, b""), log)
                lines = log.getvalue().splitlines()
                self.assertEqual([consoles.STAMP.sub("", line) for line in lines[1:]],
                                 expected + ["rig-console: drained"])
                coverage = consoles.window_coverage(lines, 2, 3, "pi", 5556)
                self.assertEqual(coverage, "observed")
                faults = [("sclang.txt", kind, line) for kind, line in consoles.scan(lines)]
                observed = [{"start": 2, "end": 3, "matron": "observed", "sclang": coverage}]
                status, what = judge.pitch({"tone44": {"dominant_hz": 440}, "faults": faults,
                                            "console_coverage": observed})
                self.assertEqual(status, verdict, what)

    def test_peer_close_flushes_the_tail_before_reconnecting(self):
        import io
        import socket

        listener = consoles.Listener("pi", 5556, "")
        with io.StringIO() as log:
            for messages in ([b"E", b"R"], [b"ROR: different connection\n"]):
                client, peer = socket.socketpair()
                with client, peer:
                    for message in messages:
                        consoles.repl.send_frame(peer, consoles.repl.OPCODE_TEXT, message)
                    consoles.repl.send_frame(peer, consoles.repl.OPCODE_CLOSE, b"")
                    with self.assertRaises(ConnectionError):
                        listener.read_until_stopped(client, consoles.FrameReader(client, b""), log)
            lines = log.getvalue().splitlines()
        self.assertEqual([consoles.STAMP.sub("", line) for line in lines], ["ER", "ROR: different connection"])
        self.assertEqual(consoles.scan(lines), [])

    def test_stop_reads_queued_faults_and_requires_a_matching_pong(self):
        from unittest.mock import patch
        import socket
        import threading
        for acknowledge in (True, False):
            with self.subTest(acknowledge=acknowledge), tempfile.TemporaryDirectory() as folder:
                client, peer = socket.socketpair()
                with client, peer:
                    peer.settimeout(3)
                    listener = consoles.Listener("pi", 5555, os.path.join(folder, "matron.txt"))
                    first, resume = threading.Event(), threading.Event()
                    original_write = listener.write
                    def write(handle, text):
                        original_write(handle, text)
                        if text == "first frame\n":
                            first.set()
                            resume.wait(3)
                    with patch.object(consoles.socket, "create_connection", return_value=client), \
                         patch.object(consoles.repl, "handshake", return_value=b""), \
                         patch.object(listener, "write", side_effect=write):
                        listener.start()
                        consoles.repl.send_frame(peer, consoles.repl.OPCODE_TEXT, b"first frame\n")
                        self.assertTrue(first.wait(3))
                        start = time.time()
                        consoles.repl.send_frame(peer, consoles.repl.OPCODE_TEXT, b"ERROR: arrived during action")
                        end = time.time()
                        listener.stopped.set()
                        resume.set()
                        _, opcode, token = consoles.repl.read_frame(peer)
                        self.assertEqual(opcode, consoles.repl.OPCODE_PING)
                        consoles.repl.send_frame(peer, consoles.repl.OPCODE_PONG, token if acknowledge else b"wrong")
                        listener.stop()
                        self.assertFalse(listener.thread.is_alive())
                    with open(listener.path) as handle:
                        lines = handle.read().splitlines()
                    self.assertEqual(consoles.scan(lines), [("sclang error", "ERROR: arrived during action")])
                    coverage = consoles.window_coverage(lines, start, end, "pi", 5555)
                    self.assertEqual(coverage == "observed", acknowledge, coverage)

    def test_peer_close_is_logged_even_when_the_listener_reconnects(self):
        from unittest.mock import Mock, patch
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "matron.txt")
            listener = consoles.Listener("pi", 5555, path)
            with patch.object(consoles.socket, "create_connection", return_value=Mock()), \
                 patch.object(consoles.repl, "handshake", return_value=b""), \
                 patch.object(consoles.repl, "read_frame", return_value=(True, consoles.repl.OPCODE_CLOSE, b"")), \
                 patch.object(listener.stopped, "wait", side_effect=lambda _: listener.stopped.set()):
                listener.run()
            with open(path) as handle:
                lines = [consoles.STAMP.sub("", line.strip()) for line in handle]
            self.assertEqual(lines, ["rig-console: listening to pi:5555",
                                     "rig-console: lost pi:5555 (peer closed)", "rig-console: stopped"])

    def test_the_faults_a_console_can_print_are_found(self):
        lines = [
            "strata: buffer 1 loaded",
            "alloc failed, increase server's memory allocation (e.g. via ServerOptions)",
            "grey count error",
            "lua: /home/we/norns/lua/core/clock.lua:61: bad argument #1 to 'resume' (coroutine expected)",
            "strata: setScale: no /synced from the server within 2 s; asking again",
            "FAILURE IN SERVER /s_new Node 1234 not found",
            "ERROR: Message 'foo' not understood.",
            "<ok>",
        ]
        kinds = [kind for kind, _ in consoles.scan(lines)]
        self.assertEqual(kinds, ["alloc failed", "grey count", "clock resume", "no synced", "server failure",
                                 "sclang error"])

    def test_a_refused_load_is_a_recurrence_of_its_filed_finding(self):
        lines = ["1764654000.1 factory: tide not loaded: the scenes in no PSET could not be kept (no name left)",
                 "scenes from /x/strata-01.pset not loaded: the scenes in no PSET could not be kept (no name left)",
                 "loaded tide"]
        found = consoles.recurrences(lines)
        self.assertEqual([issue for issue, _ in found], ["#1385", "#1385"])
        self.assertTrue(found[0][1].startswith("factory: tide"))

    def test_information_lines_pass(self):
        self.assertEqual(consoles.scan(["strata: buffer 1 loaded", "# script init", "<ok>", "loaded tide"]), [])

    def test_a_lua_error_with_a_traceback_is_found(self):
        self.assertEqual(consoles.scan(["/home/we/dust/code/strata/lib/x.lua:3: attempt to index a nil value"])[0][0],
                         "lua error")

    def test_soak_samples_are_summarized(self):
        samples = [{"t": 0, "jack_cpu": 10.0, "xruns": 0, "temp": 50.0, "matron_rss_kb": 100, "scsynth_rss_kb": 200,
                    "sclang_rss_kb": 50, "df20": 0, "df16": 0},
                   {"t": 60, "jack_cpu": 30.0, "xruns": 2, "temp": 55.0, "matron_rss_kb": 110, "scsynth_rss_kb": 200,
                    "sclang_rss_kb": 70, "df20": 3, "df16": 0}]
        summary = consoles.summarize(samples)
        self.assertEqual(summary["jack_cpu_max"], 30.0)
        self.assertEqual(summary["xruns_total"], 2)
        self.assertEqual(summary["df20_rise"], 3)
        self.assertEqual(summary["matron_rss_growth_kb"], 10)
        self.assertEqual(summary["temp_max"], 55.0)

    def test_an_xrun_is_the_rig_s_only_when_its_read_interval_meets_a_recorder_s_start_or_stop(self):
        # each read's xruns happened since the read before it; jack_rec joining
        # or leaving JACK's graph makes xruns (evidence/xruns/xrun-probe.json),
        # but a recording's steady middle is Strata's
        samples = [{"t": 0.0, "xruns": 0}, {"t": 10.0, "xruns": 2}, {"t": 12.0, "xruns": 3}, {"t": 15.0, "xruns": 0},
                   {"t": 20.0, "xruns": 4}, {"t": 30.0, "xruns": 1}, {"t": 40.0, "xruns": 5}, {"t": 50.0, "xruns": 0}]
        windows = [(10.5, 35.0)]  # a recording: its start's 4 s meet the read at 12, its stop's the read at 40
        out = consoles.attribute_xruns(samples, windows, edge_s=4.0)
        self.assertEqual(out["rig"], 8)
        self.assertEqual(out["strata"], 7)
        self.assertEqual(out["strata_reads"], [[10.0, 2], [20.0, 4], [30.0, 1]])
        self.assertEqual(consoles.attribute_xruns([{"t": 0.0, "xruns": 5}], windows),
                         {"rig": 0, "strata": 0, "strata_reads": [], "uncounted_first": 5, "reads": 1, "failed_reads": 0})

    def test_only_an_integer_xrun_read_counts_and_the_reads_are_counted(self):
        # #1799: Rig.sample keeps a sample whose in-band read failed with audio_error and no xruns
        failed = [{"t": 10.0 * i, "matron_pid": "1", "audio_error": "rig.audio() timed out"} for i in range(5)]
        self.assertEqual(consoles.attribute_xruns(failed, []), {"rig": 0, "strata": 0, "strata_reads": [], "reads": 0, "failed_reads": 5})
        odd = [{"t": 0.0, "xruns": 0}, {"t": 10.0, "xruns": 2.5}, {"t": 20.0, "xruns": True}, {"t": 30.0, "xruns": "4"},
               {"t": None, "xruns": 3}, {"t": 40.0, "xruns": 3, "error": "lost"}, {"t": 50.0, "xruns": 1}]
        out = consoles.attribute_xruns(odd, [])
        self.assertEqual((out["reads"], out["strata"]), (2, 1))
        self.assertEqual([s["t"] for s in consoles.xrun_reads(odd)], [0.0, 50.0])

    def test_every_failed_in_band_read_is_counted_as_failed(self):
        # #2032: rig.audio() clears the xrun counter, so a read that failed (Rig.sample's audio_error with no
        # xruns) lost the count since the read before it, wherever it falls (round 1: one before the first
        # counted read lost the soak's opening intervals)
        samples = [{"t": 0.0, "audio_error": "rig.audio() timed out"}, {"t": 10.0, "xruns": 0},
                   {"t": 20.0, "audio_error": "rig.audio() timed out"},
                   {"t": 25.0, "xruns": 0, "audio_error": "collectgarbage timed out"},  # its count was read
                   {"t": 30.0, "error": "ssh timed out"},  # the whole sample failed before rig.audio()
                   {"t": 40.0, "xruns": 2}, {"t": 50.0, "audio_error": "rig.audio() timed out"}]
        out = consoles.attribute_xruns(samples, [])
        self.assertEqual((out["reads"], out["strata"], out["failed_reads"]), (3, 2, 3))
        self.assertEqual(consoles.attribute_xruns(samples[1:2] + samples[3:6], [])["failed_reads"], 0)

    def test_the_soak_s_opening_read_is_the_first_counted_read(self):
        # #2051: sections.soak renames its read before the loop to xruns_before_soak; that read alone is from
        # before the run, and the loop's first read counts the soak's own first interval
        opening = {"t": 1000.0, "xruns_before_soak": 40}
        rest = [{"t": 1011.5 + 10 * i, "xruns": 0} for i in range(179)]
        out = consoles.attribute_xruns([opening, {"t": 1001.5, "xruns": 7}] + rest, [])
        self.assertEqual((out["strata"], out["uncounted_first"], out["reads"], out["failed_reads"]), (7, 40, 181, 0))
        # the loop's first read failed: the next read's count is the soak's, and the failed read is counted
        out = consoles.attribute_xruns([opening, {"t": 1001.5, "audio_error": "timed out"},
                                        {"t": 1011.5, "xruns": 12}] + rest[1:], [])
        self.assertEqual((out["strata"], out["failed_reads"]), (12, 1))
        # round 1 of #2032: reads 1 to 90 failed, then 5 xruns: the failed reads are counted
        head = [dict({"t": 1000.0 + 10 * i}, **({"audio_error": "timed out"} if i <= 90 else
                                                {"xruns": 5 if i == 91 else 0})) for i in range(1, 181)]
        out = consoles.attribute_xruns([opening] + head, [])
        self.assertEqual((out["strata"], out["failed_reads"]), (5, 90))
        # the opening read itself failed (Rig.sample kept no xruns, so the soak stored None): a failed read
        out = consoles.attribute_xruns([dict(opening, xruns_before_soak=None, audio_error="timed out")] + rest, [])
        self.assertEqual((out["strata"], out["failed_reads"]), (0, 1))

    def test_the_recorder_s_window_is_the_measured_one_none_by_default(self):
        # xruns/recorder-cost.json and recorder-cost-playing.json: 0 xruns at a
        # 300 s recording's start, middle and stop, Strata silent or playing
        self.assertEqual(consoles.RECORDER_EDGE_S, 0.0)
        samples = [{"t": 0.0, "xruns": 0}, {"t": 12.0, "xruns": 3}, {"t": 40.0, "xruns": 5}]
        self.assertEqual(consoles.attribute_xruns(samples, [(10.5, 35.0)])["strata"], 8)

    def test_a_traceback_takes_only_traceback_lines_never_an_indented_fault(self):
        faults = [("m", "lua error", "core/clock.lua:62: bad argument #1 to 'resume' (coroutine expected)"),
                  ("m", "lua error", "stack traceback:"), ("m", "lua error", "\t[C]: in function 'resume'"),
                  ("m", "lua error", "\tcore/clock.lua:62: in function <core/clock.lua:55>"),
                  ("m", "alloc failed", "   alloc failed, increase server's memory allocation")]
        filed, unfiled = judge.filed_faults(faults)
        self.assertEqual(len(filed["#1384"]), 1)
        self.assertEqual(unfiled, ["alloc failed, increase server's memory allocation"])

    def test_a_group_not_found_line_is_1386_only_when_the_probe_saw_a_missing_stage(self):
        line = "FAILURE IN SERVER /s_new Group 1012 not found"
        self.assertEqual(judge.filed_faults([("s", "server failure", line)])[1], [line])
        marked = line + " " + judge.PROBE_SAW_1386
        self.assertIn("#1386", judge.filed_faults([("s", "server failure", marked)])[0])


ENGINE_EXTENSION = """// StrataX.sc
+ Engine_Strata {
    // a constant
    chromaticMask { ^4095 }

    *classSide { ^1 }
    strataAreaScale {
        ^(
            order: 80,
            nested: { |x| x }
        )
    }
    setScale { |root, mask|
        if (true) {
            nil
        }
    }
}
"""


class Startup(unittest.TestCase):
    def test_an_extension_file_lists_its_methods(self):
        self.assertEqual(startup.engine_methods(ENGINE_EXTENSION),
                         ["chromaticMask", "strataAreaScale", "setScale"])

    def test_the_checksums_must_equal_the_commits(self):
        local = {"lib/Engine_Strata.sc": "aa", "lib/engine/StrataX.sc": "bb"}
        self.assertEqual(startup.checksum_problems(local, dict(local)), [])
        problems = startup.checksum_problems(local, {"lib/Engine_Strata.sc": "aa", "lib/engine/StrataX.sc": "cc",
                                                     "lib/engine/StrataOld.sc": "dd"})
        self.assertEqual(sorted(problems), ["differs: lib/engine/StrataX.sc", "extra on the device: lib/engine/StrataOld.sc"])
        self.assertEqual(startup.checksum_problems(local, {"lib/Engine_Strata.sc": "aa"}),
                         ["missing on the device: lib/engine/StrataX.sc"])

    def test_the_sha256sum_listing_is_read(self):
        text = "aa  dust/code/strata/lib/Engine_Strata.sc\nbb  dust/code/strata/lib/engine/StrataX.sc\n"
        self.assertEqual(startup.read_sums(text, "dust/code/strata/"),
                         {"lib/Engine_Strata.sc": "aa", "lib/engine/StrataX.sc": "bb"})

    def test_the_jack_connections_are_read_and_compared(self):
        listing = "system:capture_1\n   crone:input_1\ncrone:input_1\n   system:capture_1\nSuperCollider:out_1\n"
        pairs = startup.jack_connections(listing)
        self.assertEqual(pairs, {("crone:input_1", "system:capture_1"), ("system:capture_1", "crone:input_1")})
        self.assertEqual(startup.connection_changes(pairs, pairs), ([], []))
        added, removed = startup.connection_changes(pairs, {("system:capture_1", "crone:input_1")})
        self.assertEqual(added, [])
        self.assertEqual(removed, [("crone:input_1", "system:capture_1")])

    def test_the_sclang_start_must_follow_the_newest_engine_file(self):
        self.assertTrue(startup.engine_fresh(sclang_start=1000.0, newest_sc=999.0))
        self.assertFalse(startup.engine_fresh(sclang_start=1000.0, newest_sc=1000.5))

    def test_an_engine_file_changed_after_sclang_started_is_stale_whatever_its_mtime(self):
        # device.sh push sets each file's mtime to the commit's time (git
        # archive, rsync -t); its change time is the push's, which rsync cannot set
        listing = "1000.0 500.0 dust/code/strata/lib/Engine_Strata.sc\n" \
                  "2000.0 500.0 dust/code/strata/lib/engine/StrataMix.sc\n"
        self.assertEqual(startup.stale_engine_files(listing, sclang_start=1500.0),
                         ["dust/code/strata/lib/engine/StrataMix.sc"])
        self.assertEqual(startup.stale_engine_files(listing, sclang_start=2500.0), [])
        self.assertIn("%C@", startup.SC_TIMES)

    def test_a_deleted_engine_file_shows_as_its_folder_changed_after_sclang_started(self):
        listing = "1000.0 500.0 dust/code/strata/lib/Engine_Strata.sc\n2000.0 2000.0 dust/code/strata/lib/engine\n"
        self.assertEqual(startup.stale_engine_files(listing, sclang_start=1500.0), ["dust/code/strata/lib/engine"])
        self.assertIn("-maxdepth 0", startup.SC_TIMES)

    def boot(self):
        return {"cpuinfo_max": [1500000] * 4, "boot_modules": ""}

    def snapshot(self):
        return {"virmidi": False, "cpus": [["performance", 1500000]] * 4,
                "connections": [["crone:output_1", "system:playback_1"], ["crone:input_5", "SuperCollider:out_1"],
                                ["crone:input_3", "softcut:output_1"]]}

    def test_a_first_snapshot_must_look_like_the_boot_state(self):
        self.assertEqual(startup.boot_problems(self.snapshot(), self.boot()), [])
        limited = dict(self.snapshot(), cpus=[["performance", 600000]] + [["performance", 1500000]] * 3)
        self.assertIn("cpu0", " ".join(startup.boot_problems(limited, self.boot())))
        self.assertTrue(startup.boot_problems(dict(self.snapshot(), virmidi=True), self.boot()))
        self.assertEqual(startup.boot_problems(dict(self.snapshot(), virmidi=True),
                                               dict(self.boot(), boot_modules="snd-virmidi")), [])
        mixed = dict(self.snapshot(), cpus=[["performance", 1500000]] * 3 + [["ondemand", 1500000]])
        self.assertTrue(startup.boot_problems(mixed, self.boot()))
        for pair in (["softcut:output_1", "SuperCollider:in_1"], ["jack_rec:in_1", "crone:output_1"]):
            joined = dict(self.snapshot(), connections=self.snapshot()["connections"] + [pair])
            self.assertTrue(startup.boot_problems(joined, self.boot()), pair)

    def test_a_probe_with_no_engine_a_missing_stage_or_node_or_too_few_voices_is_an_engine_broken(self):
        self.assertIsNone(startup.engine_broken({"engine": True, "voices": 7, "missing": [], "nodes": []}))
        self.assertIn("#1387", startup.engine_broken({"engine": False, "voices": 0, "missing": [], "nodes": []}))
        self.assertIn("#1386", startup.engine_broken({"engine": True, "voices": 7, "missing": [3], "nodes": []}))
        self.assertIn("6 voices", startup.engine_broken({"engine": True, "voices": 6, "missing": [], "nodes": []}))
        self.assertIn("delay", startup.engine_broken({"engine": True, "voices": 7, "missing": [], "nodes": ["delay"]}))
        line = "rig-probe t1 engine=1 voices=7 missing= nodes=delay,master"
        self.assertEqual(startup.parse_probe(line, "t1")["nodes"], ["delay", "master"])

    def test_the_outside_state_is_put_back_to_what_was_found_not_to_fixed_values(self):
        original = {"virmidi": False, "cpus": [["ondemand", 1200000], ["ondemand", 1200000]],
                    "connections": [["a:out", "b:in"], ["b:in", "a:out"]]}
        now = {"virmidi": True, "cpus": [["performance", 600000], ["ondemand", 1200000]],
               "connections": [["a:out", "b:in"], ["b:in", "a:out"], ["c:out", "d:in"], ["d:in", "c:out"]]}
        differences = startup.outside_differences(original, now)
        self.assertEqual(len(differences), 3, differences)
        commands = startup.put_back_commands(original, now)
        joined = "\n".join(commands)
        self.assertIn("modprobe -r snd-virmidi", joined)
        self.assertIn("echo ondemand | sudo tee /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor", joined)
        self.assertIn("echo 1200000 | sudo tee /sys/devices/system/cpu/cpu0/cpufreq/scaling_max_freq", joined)
        self.assertNotIn("cpu1/", joined)
        self.assertNotIn("1500000", joined)
        self.assertIn("jack_disconnect c:out d:in", joined)
        self.assertEqual(startup.put_back_commands(original, original), [])
        self.assertEqual(startup.outside_differences(original, original), [])

    def test_no_fixed_put_back_values_are_left(self):
        # the put-back reads what the rig found (outside-original.json), never a fresh norns' assumed values
        for name in ("CPU_GOVERNOR", "CPU_MAX_KHZ", "NORNS_CONNECTIONS", "restore_connections"):
            self.assertFalse(hasattr(startup, name), name)
        command = startup.cpu_limit_command(600000)
        self.assertIn("echo 600000 | sudo tee $c/scaling_max_freq", command)
        self.assertNotIn("scaling_governor", command)
        with self.assertRaises(ValueError):
            startup.outside_state(None, original=None)

    def test_a_kept_folder_passes_only_while_the_rig_s_own_set_aside_window_is_open(self):
        lines = ["dust/data/strata", "dust/data/strata-kept-2026-12-02"]
        self.assertFalse(startup.kept_check(lines, None)[0])
        ok, detail, _ = startup.kept_check(lines, "strata-kept-2026-12-02")
        self.assertTrue(ok)
        self.assertIn("set aside by the rig", detail)
        self.assertFalse(startup.kept_check(lines + ["dust/data/strata-kept-2026-11-30"], "strata-kept-2026-12-02")[0])
        self.assertFalse(startup.kept_check(["dust/data/strata"], "strata-kept-2026-12-02")[0])  # the window lost
        self.assertTrue(startup.kept_check(["dust/data/strata"], None)[0])

    def test_the_cpu_listing_is_read_per_core(self):
        self.assertEqual(startup.parse_cpus("performance 1500000\nperformance 600000\n"),
                         [["performance", 1500000], ["performance", 600000]])

    def test_the_replies_tell_refused_from_not_yet(self):
        self.assertEqual(startup.repl_state("ConnectionRefusedError: [Errno 111] Connection refused"), "refused")
        self.assertEqual(startup.repl_state("ready: lua\n<ok>\n"), "ready")
        self.assertEqual(startup.repl_state(""), "not yet")

    def test_matron_has_started_only_once_its_startup_status_is_printed(self):
        # the REPL answers before matron's startup resumes the last script
        # (or clears it: NO SCRIPT), so a load sent then is undone
        early = "Dec 02 07:34:09 norns ws-wrapper[9518]: # script load: /home/we/dust/code/strata/strata.lua\n"
        self.assertIsNone(startup.matron_started(early))
        self.assertEqual(startup.matron_started(early + "Dec 02 07:34:11 norns ws-wrapper[9518]: "
                                                         "norns.startup_status.ok\n"), "ok")
        self.assertEqual(startup.matron_started("x ws-wrapper[1]: norns.startup_status.timeout\n"), "timeout")


class Bookkeeping(unittest.TestCase):
    def rig(self, folder):
        import rig as rigmod
        return rigmod, rigmod.Rig("device.invalid", folder, results_path=os.path.join(folder, "R.md"))

    def test_a_recurrence_is_kept_and_counted_in_the_results(self):
        with tempfile.TemporaryDirectory() as folder:
            _, r = self.rig(folder)
            r.recurrence("#1386", "voice 6's mix stage is not on the server", "4/probe.txt")
            r.recurrence("#1386", "voice 2's mix stage is not on the server", "8/probe.txt")
            with open(os.path.join(folder, "R.md"), encoding="utf-8") as handle:
                self.assertIn("| #1386 | 2 |", handle.read())

    def test_1587_closed_evidence_keeps_its_identity_across_repeated_names(self):
        with tempfile.TemporaryDirectory() as folder:
            _, r = self.rig(folder)
            path = r.save_json("16", "observation", {"reading": "failed"})
            os.utime(path, (10000, 10000))
            r.recurrence("#1391", "lost engine command", "16/observation.json")
            r.save_json("16", "observation", {"reading": "clean"})
            r.save_json("16", "observation", {"reading": "clean again"})
            seen = r.read_json("recurrences.json", {})["#1391"][0]
            self.assertEqual(r.read_json(seen["evidence"], None), {"reading": "failed"})

    def test_1587_legacy_compound_recurrence_keeps_only_unambiguous_paths(self):
        with tempfile.TemporaryDirectory() as folder:
            _, r = self.rig(folder)
            names = ["17/each-set-pi4.json", "17/each-set-cm3-proxy.json"]
            observed_run = {"commit": "original", "date": "2026-12-02 18:33"}
            r.save_json("17", "each-set-pi4", {"loss": 509}, run=observed_run)
            r.save_json("17", "each-set-cm3-proxy", {"loss": 3}, run=observed_run)
            r.write_json_atomic("recurrences.json", {"#1391": [
                {"what": "509 lost", "at": "2026-12-02 18:33:51", "evidence": ", ".join(names)}]})
            r.save_json("17", "each-set-pi4", {"loss": 0})
            seen = r.read_json("recurrences.json", {})["#1391"][0]
            self.assertEqual(seen["evidence"], names[1])
            self.assertEqual(seen["unresolved_evidence"], [names[0]])

    def test_a_removed_observation_is_not_replaced_by_a_clean_file_of_the_same_name(self):
        with tempfile.TemporaryDirectory() as folder:
            _, r = self.rig(folder)
            path = r.save_json("17", "result", {"loss": 10})
            r.recurrence("#1391", "10 lost", "17/result.json")
            os.unlink(path)
            r.save_json("17", "result", {"loss": 0})
            seen = r.read_json("recurrences.json", {})["#1391"][0]
            self.assertEqual(seen["evidence"], "")
            self.assertEqual(seen["unresolved_evidence"], ["17/result.json"])

    def test_a_pruned_member_of_an_archived_folder_cannot_be_cited(self):
        with tempfile.TemporaryDirectory() as folder:
            _, r = self.rig(folder)
            for name in ("wav", "metrics"):
                r.save_json("4/capture", name, {"loss": 10})
            r.recurrence("#1391", "loss", "4/capture/wav.json, 4/capture/metrics.json")
            os.unlink(os.path.join(folder, "4/capture/wav.json"))
            r.evidence_path("4", "capture")
            seen = r.read_json("recurrences.json", {})["#1391"][0]
            self.assertEqual(seen.get("unresolved_evidence"), ["4/capture/wav.json"])
            self.assertEqual(r.read_json(seen["evidence"], None), {"loss": 10})

    def test_1587_a_recurrence_midtrial_keeps_the_measured_prefix(self):
        with tempfile.TemporaryDirectory() as folder:
            _, r = self.rig(folder)
            evidence = "1388/load-xruns.json"
            r.save_json("1388", "load-xruns", {"trials": ["old"]})
            data = {"trials": [1]}
            r.recurrence("#1388", "first trial", evidence, partial=data)
            data["trials"].append(2)
            r.recurrence("#1388", "second trial", evidence, partial=data)
            r.save_json("1388", "load-xruns", data)
            r.save_json("1388", "load-xruns", {"trials": [0]})
            first, second = r.read_json("recurrences.json", {})["#1388"]
            self.assertEqual(r.read_json(first["evidence"], None), {"trials": [1]})
            self.assertEqual(r.read_json(second["evidence"], None), {"trials": [1, 2]})

    def test_a_recurrence_follows_its_file_when_a_later_run_moves_it_aside(self):
        with tempfile.TemporaryDirectory() as folder:
            _, r = self.rig(folder)
            r.write_json_atomic("expected.json", {"commit": "abc"})
            path = r.save_json("1388", "load-gaps-high-60s-abc", {"trials": [{"xruns": 1}]})
            written = time.mktime(time.strptime("2026-12-02 16:06:26", "%Y-%m-%d %H:%M:%S"))
            os.utime(path, (written, written))
            r.write_json_atomic("recurrences.json", {"#1388": [
                {"at": "2026-12-02 16:06:12", "what": "1 xruns at a load", "evidence": "1388/load-gaps-high-60s-abc.json"},
                {"at": "2026-12-02 16:09:40", "what": "1 xruns at a load", "evidence": "1388/load-gaps-high-60s-abc.json"}]})
            r.save_json("1388", "load-gaps-high-60s-abc", {"trials": [{"xruns": 1}]})  # the later run's file
            seen = r.read_json("recurrences.json", {})["#1388"]
            self.assertEqual(seen[0]["evidence"], "1388/load-gaps-high-60s-abc-20261202-160626.json")
            self.assertEqual(seen[1]["evidence"], "1388/load-gaps-high-60s-abc.json")  # the later run's own
            self.assertTrue(os.path.exists(os.path.join(folder, seen[0]["evidence"])))

    def test_rejudge_points_a_recurrence_at_the_kept_file_that_holds_it(self):
        import rejudge
        with tempfile.TemporaryDirectory() as folder:
            _, r = self.rig(folder)
            os.makedirs(os.path.join(folder, "1388"))
            for name in ("load-gaps-high-60s-abc-20261202-160626.json", "load-gaps-high-60s-abc.json"):
                with open(os.path.join(folder, "1388", name), "w", encoding="utf-8") as handle:
                    handle.write("{}")
            later = time.mktime(time.strptime("2026-12-02 16:10:30", "%Y-%m-%d %H:%M:%S"))
            os.utime(os.path.join(folder, "1388", "load-gaps-high-60s-abc.json"), (later, later))
            r.write_json_atomic("recurrences.json", {"#1388": [
                {"at": "2026-12-02 16:06:12", "what": "1 xruns at a load", "evidence": "1388/load-gaps-high-60s-abc.json"},
                {"at": "2026-12-02 05:31:16", "what": "2 xruns", "evidence": "1388/load-xruns-standard-16s-full.json"}]})
            rejudge.rejudge(r, only=["#1388"])
            seen = r.read_json("recurrences.json", {})["#1388"]
            self.assertEqual(seen[0]["evidence"], "1388/load-gaps-high-60s-abc-20261202-160626.json")
            self.assertEqual(seen[1]["evidence"], "1388/load-xruns-standard-16s-full.json")  # no kept versions: left

    def test_judge_load_gaps_reads_every_run_s_file_the_kept_ones_too(self):
        import section1388
        fixed = judge.FIX_1388_COMMITS[0]
        with tempfile.TemporaryDirectory() as folder:
            _, r = self.rig(folder)
            os.makedirs(os.path.join(folder, "1388"))

            def run(seconds, xruns, shams=None):
                out = {"slot_seconds": seconds, "tier": "high", "commit": fixed, "cpu_limited": False,
                       "proof": {"stall_s": 0.5, "gap_s": 0.5}, "quiet": {"seconds": 20, "xruns": 0, "gap_s": 0.009},
                       "decodes_s": [0.045] * 3, "trials": [{"load_s": 1.0, "xruns": x, "gap_s": 0.02} for x in xruns]}
                if shams is not None:
                    out["shams"] = [{"xruns": x} for x in shams]
                return out
            files = {"load-gaps-high-16s-%s.json" % fixed[:8]: run(16, (0, 0, 0), (0, 0, 0)),
                     "load-gaps-high-60s-%s-20261202-160626.json" % fixed[:8]: run(60, (0, 1, 0)),
                     "load-gaps-high-60s-%s.json" % fixed[:8]: run(60, (0, 0, 0), (0, 0, 0))}
            for name, out in files.items():
                with open(os.path.join(folder, "1388", name), "w", encoding="utf-8") as handle:
                    json.dump(out, handle)
            section1388.judge_load_gaps(r)
            entry = r.read_json("verdicts.json", {})["#1388"]
            self.assertEqual(entry["verdict"], judge.FAILED, entry["what"])
            self.assertIn("-20261202-160626.json", entry["what"])
            self.assertIn("-20261202-160626.json", entry["evidence"])

    def test_a_verdict_keeps_the_recurrences(self):
        with tempfile.TemporaryDirectory() as folder:
            _, r = self.rig(folder)
            r.recurrence("#1387", "no running engine", "4/probe.txt")
            r.verdict("3.1", "PASSED", "saw it", "3/a.json")
            with open(os.path.join(folder, "R.md"), encoding="utf-8") as handle:
                text = handle.read()
            self.assertIn("| #1387 | 1 |", text)
            self.assertIn("| 3.1 |", text)

    def fake_device(self, state):
        class Fake:
            def __init__(self):
                self.commands = []

            def ssh(self, command, timeout=60, check=True):
                self.commands.append(command)
                if command.startswith("lsmod"):
                    out = "1" if state["virmidi"] else "0"
                elif command.startswith("for c in"):
                    out = "\n".join("%s %d" % tuple(c) for c in state["cpus"])
                elif command.startswith("jack_lsp -c"):
                    out = "".join("%s\n   %s\n" % tuple(p) for p in state["connections"])
                else:
                    if "scaling_max_freq" in command:
                        core = int(re.search(r"cpu(\d+)/", command).group(1))
                        state["cpus"][core] = [re.search(r"echo (\w+) \|", command).group(1),
                                               int(re.search(r"echo (\d+) \| sudo tee \S+scaling_max", command).group(1))]
                    if "modprobe -r" in command and not state.get("stuck"):
                        state["virmidi"] = False
                    out = ""
                return (0, out) if not check else out
        return Fake()

    def fake_with_storage(self, state):
        """The fake device, also answering the boot listing and holding the
        rig's saved original in its audio folder (state["files"])."""
        fake = self.fake_device(state)
        plain = fake.ssh
        state.setdefault("files", {})
        state.setdefault("boot", "1200000\n--modules--\n")

        def ssh(command, timeout=60, check=True):
            import base64
            if command.startswith(startup.BOOT_LISTING[:20]):
                fake.commands.append(command)
                out = state["boot"]
            elif "rig.lock" in command:
                fake.commands.append(command)
                path = re.search(r"(\S*rig\.lock)", command).group(1)
                if command.startswith("rm -f"):
                    state["files"].pop(path, None)
                    out = ""
                elif path in state["files"]:
                    out = state["files"][path]
                else:
                    state["files"][path] = re.search(r"echo '([^']*)' >", command).group(1)
                    out = "locked\n"
            elif "outside-original.json" in command:
                fake.commands.append(command)
                path = re.search(r"(\S*outside-original\.json)", command).group(1)
                if "base64 -d" in command:
                    state["files"][path] = base64.b64decode(re.search(r"echo (\S+) \|", command).group(1)).decode()
                    out = ""
                elif command.startswith("rm -f"):
                    state["files"].pop(path, None)
                    out = ""
                else:
                    out = state["files"].get(path, "")
            else:
                return plain(command, timeout=timeout, check=check)
            return (0, out) if not check else out
        fake.ssh = ssh
        return fake

    def test_a_second_rig_refuses_while_one_holds_the_lock(self):
        state = {"virmidi": False, "cpus": [["ondemand", 1500000]], "connections": [["crone:o", "system:i"]]}
        with tempfile.TemporaryDirectory() as folder:
            _, first = self.rig(folder)
            _, second = self.rig(folder)
            first.device = second.device = self.fake_with_storage(state)
            first.begin_run()
            with self.assertRaises(norns.RigError) as refused:
                second.begin_run()
            self.assertIn("rig.lock", str(refused.exception))
            self.assertNotIn("\n", str(refused.exception))
            first.end_run()
            second.begin_run()
            second.end_run()
            self.assertFalse([p for p in state["files"] if p.endswith("rig.lock")])

    def test_outside_ok_takes_an_unusual_state_as_the_original_and_says_so(self):
        state = {"virmidi": False, "cpus": [["ondemand", 600000]], "connections": [["crone:o", "system:i"]]}
        with tempfile.TemporaryDirectory() as folder:
            rigmod, r = self.rig(folder)
            r.outside_ok = True
            r.device = self.fake_with_storage(state)
            r.begin_run()
            self.assertTrue([p for p in state["files"] if p.endswith("outside-original.json")])
            r.write_results()
            with open(os.path.join(folder, "RESULTS.md"), encoding="utf-8") as handle:
                head = handle.read().split("| Section |")[0]
            self.assertIn("--outside-ok", head)
            self.assertIn("600000", head)
            r.end_run()

    def test_check_s_first_snapshot_keeps_the_original_and_leaves_no_lock(self):
        state = {"virmidi": False, "cpus": [["ondemand", 1500000]], "connections": [["crone:o", "system:i"]]}
        with tempfile.TemporaryDirectory() as folder:
            _, r = self.rig(folder)
            r.device = self.fake_with_storage(state)
            r.keep_first_original()
            self.assertTrue([p for p in state["files"] if p.endswith("outside-original.json")])
            self.assertFalse([p for p in state["files"] if p.endswith("rig.lock")])
            r.begin_run()  # the next run is not refused
            r.end_run()

    def test_a_refused_first_snapshot_releases_the_lock(self):
        state = {"virmidi": True, "cpus": [["ondemand", 1500000]], "connections": [["crone:o", "system:i"]],
                 "boot": "1500000\n--modules--\n"}
        with tempfile.TemporaryDirectory() as folder:
            _, r = self.rig(folder)
            r.device = self.fake_with_storage(state)
            with self.assertRaises(norns.RigError):
                r.begin_run()
            self.assertFalse([p for p in state["files"] if p.endswith("rig.lock")])

    def test_a_run_puts_the_outside_state_back_to_what_it_first_found(self):
        state = {"virmidi": False, "cpus": [["ondemand", 1200000]], "connections": [["crone:o", "system:i"]]}
        with tempfile.TemporaryDirectory() as folder:
            _, r = self.rig(folder)
            r.device = self.fake_with_storage(state)
            r.begin_run()
            state["cpus"][0] = ["performance", 600000]  # a step's CM3 proxy
            state["virmidi"] = True
            self.assertEqual(r.end_run(), [])
            self.assertEqual(state["cpus"][0], ["ondemand", 1200000])
            self.assertFalse(state["virmidi"])

    def test_the_original_is_kept_on_the_device_so_a_new_out_folder_after_a_killed_run_puts_it_back(self):
        state = {"virmidi": False, "cpus": [["ondemand", 1200000]], "connections": [["crone:o", "system:i"]]}
        with tempfile.TemporaryDirectory() as first, tempfile.TemporaryDirectory() as second:
            _, r = self.rig(first)
            r.device = self.fake_with_storage(state)
            r.begin_run()
            state["cpus"][0] = ["ondemand", 600000]  # the run is killed here: no end_run
            _, later = self.rig(second)
            later.device = r.device
            with self.assertRaises(norns.RigError):  # its lock is left: refused until removed by name
                later.begin_run()
            stale = [p for p in state["files"] if p.endswith("rig.lock")]
            self.assertEqual(len(stale), 1)
            state["files"].pop(stale[0])
            later.begin_run()
            self.assertEqual(state["cpus"][0], ["ondemand", 1200000])
            self.assertTrue(state["files"])  # kept until a clean end
            self.assertEqual(later.end_run(), [])
            self.assertEqual(state["files"], {})  # a clean end removes it

    def test_a_first_snapshot_not_like_the_boot_state_is_refused(self):
        state = {"virmidi": False, "cpus": [["ondemand", 600000]], "connections": [["crone:o", "system:i"]]}
        with tempfile.TemporaryDirectory() as folder:
            rigmod, r = self.rig(folder)
            r.device = self.fake_with_storage(state)
            with self.assertRaises(rigmod.norns.RigError):
                r.begin_run()
            self.assertEqual(state["files"], {})

    def test_a_put_back_that_fails_makes_the_run_exit_non_zero(self):
        state = {"virmidi": False, "cpus": [["ondemand", 1200000]], "connections": [["crone:o", "system:i"]],
                 "stuck": True}
        with tempfile.TemporaryDirectory() as folder:
            rigmod, r = self.rig(folder)
            r.device = self.fake_with_storage(state)
            r.publish = lambda section=None: None

            def body():
                state["virmidi"] = True  # a step loads virmidi, and its removal does not take
                return 0
            self.assertNotEqual(rigmod.run_with_put_back(r, body), 0)
            state["stuck"] = False
            self.assertEqual(rigmod.run_with_put_back(r, lambda: 0), 0)

    def test_sigterm_and_sighup_run_the_put_back_and_a_second_signal_does_not_cut_it(self):
        import signal
        saved = {s: signal.getsignal(s) for s in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT)}
        try:
            for number in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):  # Ctrl-C too: a second one is ignored
                with tempfile.TemporaryDirectory() as folder:
                    rigmod, r = self.rig(folder)
                    rigmod.install_signal_handlers()
                    put_back = []
                    r.begin_run = lambda: None
                    r.publish = lambda section=None: None

                    def end_run():
                        os.kill(os.getpid(), number)  # a second signal, in the put-back
                        for _ in range(20):
                            __import__("time").sleep(0.01)
                        put_back.append("done")
                        return []
                    r.end_run = end_run

                    def body():
                        os.kill(os.getpid(), number)
                        for _ in range(100):
                            __import__("time").sleep(0.01)
                        return 0
                    signal.signal(signal.SIGINT, signal.default_int_handler)
                    with self.assertRaises((SystemExit, KeyboardInterrupt)) as stop:
                        rigmod.run_with_put_back(r, body)
                    if isinstance(stop.exception, SystemExit):
                        self.assertNotEqual(stop.exception.code, 0)
                    self.assertEqual(put_back, ["done"])
        finally:
            for number, handler in saved.items():
                signal.signal(number, handler)

    def test_check_refuses_while_a_run_holds_the_lock_and_puts_nothing_back(self):
        state = {"virmidi": False, "cpus": [["ondemand", 600000]], "connections": [["crone:o", "system:i"]]}
        with tempfile.TemporaryDirectory() as folder:
            rigmod, r = self.rig(folder)
            r.device = self.fake_with_storage(state)
            state["files"][rigmod.LOCK_ON_DEVICE] = "elsewhere pid 1 since 2026-12-02 10:00:00"
            state["files"][rigmod.ORIGINAL_ON_DEVICE] = json.dumps(
                {"virmidi": False, "cpus": [["ondemand", 1200000]], "connections": [["crone:o", "system:i"]]})
            ran = []
            saved = rigmod.startup.run
            rigmod.startup.run = lambda *a, **k: ran.append(k) or []
            try:
                with self.assertRaises(norns.RigError) as refused:
                    rigmod.with_lock(r, lambda: r.check("abc"))
            finally:
                rigmod.startup.run = saved
            self.assertIn("elsewhere pid 1", str(refused.exception))
            self.assertEqual(ran, [])
            self.assertEqual(state["cpus"][0], ["ondemand", 600000])  # the running step's CPU limit kept
            self.assertFalse([c for c in r.device.commands if "scaling_max_freq" in c and "tee" in c])

    def test_check_holds_the_lock_while_it_puts_the_outside_state_back(self):
        state = {"virmidi": False, "cpus": [["ondemand", 600000]], "connections": [["crone:o", "system:i"]]}
        with tempfile.TemporaryDirectory() as folder:
            rigmod, r = self.rig(folder)
            r.device = self.fake_with_storage(state)
            state["files"][rigmod.ORIGINAL_ON_DEVICE] = json.dumps(
                {"virmidi": False, "cpus": [["ondemand", 1200000]], "connections": [["crone:o", "system:i"]]})
            held = []
            saved = rigmod.startup.run
            rigmod.startup.run = lambda *a, **k: held.append(rigmod.LOCK_ON_DEVICE in state["files"]) or []
            try:
                rigmod.with_lock(r, lambda: r.check("abc"))
            finally:
                rigmod.startup.run = saved
            self.assertEqual(held, [True])
            self.assertEqual(state["cpus"][0], ["ondemand", 1200000])  # put back, under the lock
            self.assertNotIn(rigmod.LOCK_ON_DEVICE, state["files"])
            # outside the lock, check refuses to put anything back
            with self.assertRaises(norns.RigError):
                r.check("abc")

    def test_restart_load_record_and_shot_refuse_while_a_run_holds_the_lock(self):
        import rig as rigmod
        state = {"virmidi": False, "cpus": [["ondemand", 1200000]], "connections": [["crone:o", "system:i"]],
                 "files": {rigmod.LOCK_ON_DEVICE: "elsewhere pid 1"}}
        fake = self.fake_with_storage(state)
        self.assertEqual(set(rigmod.LOCKED), {"check", "restart", "load", "record", "shot"})
        touched = []

        class Held(rigmod.Rig):
            def __init__(self, *a, **k):
                super().__init__(*a, **k)
                self.device = fake

            def restart(self, *a, **k):
                touched.append("restart")

            def load_script(self, *a, **k):
                touched.append("load")

            def record(self, *a, **k):
                touched.append("record")

            def shot(self, *a, **k):
                touched.append("shot")

        saved = (rigmod.Rig, sys.argv)
        with tempfile.TemporaryDirectory() as folder:
            try:
                rigmod.Rig = Held
                for command in (["restart"], ["load"], ["record", "3", "x"], ["shot", "x"]):
                    sys.argv = ["rig.py", "--host", "device.invalid", "--out", folder] + command
                    with self.assertRaises(norns.RigError):
                        rigmod.main()
            finally:
                rigmod.Rig, sys.argv = saved
        self.assertEqual(touched, [])

    def test_a_sigterm_or_sighup_to_a_locked_command_releases_the_lock(self):
        import signal
        import rig as rigmod
        for number in (signal.SIGTERM, signal.SIGHUP):
            state = {"virmidi": False, "cpus": [["ondemand", 1200000]], "connections": [["crone:o", "system:i"]],
                     "files": {}}
            fake = self.fake_with_storage(state)
            held = []

            class Killed(rigmod.Rig):
                def __init__(self, *a, **k):
                    super().__init__(*a, **k)
                    self.device = fake

                def record(self, *a, **k):
                    held.append(rigmod.LOCK_ON_DEVICE in state["files"])
                    os.kill(os.getpid(), number)  # a tool's timeout or a closed terminal, mid-command
                    time.sleep(1)

            saved = (rigmod.Rig, sys.argv, {n: signal.getsignal(n) for n in (signal.SIGTERM, signal.SIGHUP)})
            with tempfile.TemporaryDirectory() as folder:
                try:
                    rigmod.Rig = Killed
                    signal.signal(number, signal.SIG_IGN)  # (never the default, which would end this test run)
                    sys.argv = ["rig.py", "--host", "device.invalid", "--out", folder, "record", "3", "x"]
                    with self.assertRaises(SystemExit) as stop:
                        rigmod.main()
                    self.assertEqual(stop.exception.code, 128 + number)
                finally:
                    rigmod.Rig, sys.argv = saved[0], saved[1]
                    for n, handler in saved[2].items():
                        signal.signal(n, handler)
            self.assertEqual(held, [True])
            self.assertNotIn(rigmod.LOCK_ON_DEVICE, state["files"], "the lock released on the signal")

    def test_a_verdict_after_a_broken_engine_probe_fails_naming_the_recurrence(self):
        with tempfile.TemporaryDirectory() as folder:
            _, r = self.rig(folder)
            r.note_probe({"engine": True, "voices": 7, "missing": [3], "nodes": []}, "3/probe.txt")
            r.verdict("3.1", "PASSED", "saw it", "3/a.json")
            entry = r.read_json("verdicts.json", {})["3.1"]
            self.assertEqual(entry["verdict"], "FAILED")
            self.assertIn("engine broken: #1386 recurrence", entry["what"])
            r.verdict("3.2", "PROXY", "stood in", "3/b.json")
            self.assertEqual(r.read_json("verdicts.json", {})["3.2"]["verdict"], "FAILED")
            for verdict in ("NOT YET", "NOT DONE"):
                r.verdict("3.3", verdict, "not measured", "3/c.json")
                self.assertEqual(r.read_json("verdicts.json", {})["3.3"]["verdict"], verdict)

    def test_a_whole_probe_after_a_reload_clears_a_broken_engine(self):
        with tempfile.TemporaryDirectory() as folder:
            _, r = self.rig(folder)
            r.note_probe({"engine": True, "voices": 7, "missing": [3], "nodes": []}, "3/probe.txt")
            r.note_probe({"engine": True, "voices": 7, "missing": [], "nodes": []}, "3/probe2.txt")
            self.assertIsNone(r.engine_broken)
            r.verdict("3.1", "PASSED", "saw it", "3/a.json")
            self.assertEqual(r.read_json("verdicts.json", {})["3.1"]["verdict"], "PASSED")

    def test_a_failure_in_a_counted_step_says_whether_commands_were_lost(self):
        with tempfile.TemporaryDirectory() as folder:
            _, r = self.rig(folder)
            r.counting = lambda: {"sclang_received": 90, "lua_sent": 100}
            r.verdict("7.3", "FAILED", "voices silent", "7/a.json")
            r.verdict("7.2", "PASSED", "clean", "7/b.json")
            verdicts = r.read_json("verdicts.json", {})
            self.assertTrue(verdicts["7.3"]["what"].startswith("#1391: 10 of 100 engine commands lost in this step "
                                                               "(whether this verdict comes from them is not shown)"))
            # a loss in a passing step is recorded too (review finding 13)
            self.assertIn("#1391: 10 of 100 engine commands lost", verdicts["7.2"]["what"])
            self.assertEqual(len(r.read_json("recurrences.json", {})["#1391"]), 2)
            r.counting = lambda: {"sclang_received": 100, "lua_sent": 100}
            r.verdict("7.4", "FAILED", "xruns", "7/c.json")
            self.assertIn("none lost (not #1391)", r.read_json("verdicts.json", {})["7.4"]["what"])

    def test_every_step_is_quiet_or_named_as_playing_its_own_way(self):
        # a step that measures sound runs with the tour and the patterns stopped (sections.run_step); one that
        # plays a set, reloads or measures no sound is named in LEAVE_PLAYING: a new step must choose
        self.assertEqual(set(sections.STEPS), sections.QUIET | sections.LEAVE_PLAYING)
        self.assertFalse(sections.QUIET & sections.LEAVE_PLAYING)
        for name in ("pitch_44k", "karplus_level", "late_load_start", "freeze_hold", "filter_sends"):
            self.assertIn(name, sections.QUIET)
        calls = []

        class Rig:
            counting = None

        original = (sections.late.quiet_strata, sections.late.unquiet_strata)
        sections.late.quiet_strata = lambda rig: calls.append("quiet") or {"tour": True, "patterns": False}
        sections.late.unquiet_strata = lambda rig, kept: calls.append(("unquiet", kept["tour"]))
        sections.STEPS["rig_test_step"] = lambda rig: calls.append("step") or 0
        try:
            sections.QUIET = sections.QUIET | {"rig_test_step"}
            self.assertEqual(sections.run_step(Rig(), "rig_test_step"), 0)
        finally:
            sections.late.quiet_strata, sections.late.unquiet_strata = original
            del sections.STEPS["rig_test_step"]
            sections.QUIET = sections.QUIET - {"rig_test_step"}
        self.assertEqual(calls, ["quiet", "step", ("unquiet", True)])

    def test_the_steps_that_load_a_set_or_switch_sources_are_counted(self):
        for name in ("each_set", "cm3", "first_run", "tour_stop", "late_load_start", "late_take", "freeze_hold",
                     "loop_region", "variation", "filter_sends"):
            self.assertIn(name, sections.COUNTED)
            self.assertIn(name, sections.STEPS)
        self.assertNotIn("karplus_level", sections.COUNTED)

    def test_rig_sh_counts_names_an_event_and_refuses_an_unknown_one(self):
        here = os.path.dirname(os.path.abspath(__file__))
        with open(os.path.join(here, "rig.sh"), encoding="utf-8") as handle:
            self.assertIn(" counts ", handle.read())
        self.assertEqual(section17.event_labels("first_run,set:tide,switches,save,reload"),
                         ["first_run", "set:tide", "switches", "save", "reload"])
        with self.assertRaises(ValueError):
            section17.event_labels("first_run,sweitches")
        # 17.8's session: a restart first (sclang's counters start again), then loads, a take, saves, freezes
        # and scene changes; a restart anywhere but first is refused (the counting hooks would not survive it)
        self.assertEqual(section17.event_labels("restart,set:tide,load,take,save,freeze,scenes"),
                         ["restart", "set:tide", "load", "take", "save", "freeze", "scenes"])
        with self.assertRaises(ValueError):
            section17.event_labels("save,restart")

    def test_the_recorder_s_edges_are_the_last_reads_with_xruns_near_its_start_and_stop(self):
        # (seconds from the start or the stop, xruns since the last read, phase)
        reads = ([(t, 0, "idle") for t in range(10, 61, 10)]
                 + [(1, 0, "start"), (2, 2, "start"), (3, 1, "start"), (4, 0, "start")]
                 + [(t, 0, "start") for t in range(5, 31)]
                 + [(t, 1 if t == 150 else 0, "middle") for t in range(40, 301, 10)]
                 + [(1, 3, "stop"), (2, 0, "stop")] + [(t, 0, "stop") for t in range(3, 31)])
        out = judge.recorder_window(reads)
        self.assertEqual(out["start_edge_s"], 3)
        self.assertEqual(out["stop_edge_s"], 1)
        self.assertEqual(out["middle_xruns"], 1)
        self.assertEqual(out["idle_xruns"], 0)
        self.assertEqual(out["edge_s"], 3)

    def test_counts_unread_say_so(self):
        what, lost = judge.with_counts("xruns", None)
        self.assertFalse(lost)
        self.assertIn("in-band counts unread", what)

    def test_preflight_probes_the_engine_when_strata_is_loaded(self):
        with tempfile.TemporaryDirectory() as folder:
            _, r = self.rig(folder)
            r.write_json_atomic("expected.json", {"commit": "abc"})
            probed = []
            r.check = lambda *a, **k: (True, [])
            r.strata_loaded = lambda: True
            r.probe_engine = lambda section="probe", wait=20.0: probed.append(section) or {
                "engine": True, "voices": 7, "missing": [], "nodes": []}
            sent = []

            class Device:
                def sc(self, text, wait=0, until=None):
                    sent.append(text)
                    return "rig-leftovers off"
            r.device = Device()
            r.preflight()
            self.assertEqual(probed, ["startup"])
            # a killed run's sclang routine and receive function (load_gaps' 1 ms ticker, the lateness step's
            # hits) removed at the next run's start
            self.assertEqual(len(sent), 1)
            self.assertIn("~rigTicker.stop", sent[0])
            self.assertIn("removeOSCRecvFunc(~rigHitFunc)", sent[0])

    def test_rig_sh_knows_every_command_of_rig_py(self):
        with open(os.path.join(HERE, "rig.py"), encoding="utf-8") as handle:
            commands = set(re.findall(r'if command == "([a-z_-]+)"', handle.read()))
        with open(os.path.join(HERE, "rig.sh"), encoding="utf-8") as handle:
            listed = set(re.search(r'commands=" ([^"]*) "', handle.read()).group(1).split())
        self.assertEqual(commands - listed, set())

    def test_the_judge_steps_read_only_saved_evidence_and_never_reach_the_device(self):
        import rig as rigmod
        self.assertEqual(sections.OFFLINE, {"judge_proof4", "judge_each_set", "judge_reloads", "judge_backups", "judge_load_steps",
                                            "rejudge_soak", "judge_load_gaps"})
        self.assertTrue(sections.OFFLINE <= set(sections.STEPS))
        with open(os.path.join(HERE, "rig.sh"), encoding="utf-8") as handle:
            listed = set(re.search(r'offline_steps=" ([^"]*) "', handle.read()).group(1).split())
        self.assertEqual(listed, set(sections.OFFLINE))

        def refuse(*_args, **_kwargs):
            raise AssertionError("a judge step reached the device")
        saved = (norns.Device.ssh, norns.Device.repl, sys.argv)
        with tempfile.TemporaryDirectory() as folder:
            os.makedirs(os.path.join(folder, "17"))
            sound = {"silent": False, "rms_db": [-20.0, -20.0], "peak_db": [-9.0, -9.0]}
            with open(os.path.join(folder, "17", "each-set-pi4.json"), "w", encoding="utf-8") as handle:
                json.dump({"tide": {"ends_on": {"scene": "1"}, "patterns_on": "true", "faults": [],
                                    "still": {"1": sound}, "steps": {"1": sound}}}, handle)
            try:
                norns.Device.ssh = norns.Device.repl = refuse
                sys.argv = ["rig.py", "--host", "device.invalid", "--out", folder, "step", "judge_each_set"]
                self.assertEqual(rigmod.main(), 0)
            finally:
                norns.Device.ssh, norns.Device.repl, sys.argv = saved
            with open(os.path.join(folder, "verdicts.json"), encoding="utf-8") as handle:
                self.assertIn("17.4", json.load(handle))

    def test_a_verdict_typed_by_hand_needs_its_override_reason(self):
        with tempfile.TemporaryDirectory() as folder:
            import rig as rigmod
            argv = ["rig.py", "--host", "device.invalid", "--out", folder, "--results", os.path.join(folder, "R.md"),
                    "verdict", "3.1", "PASSED", "saw it"]
            saved = sys.argv
            try:
                sys.argv = argv
                with self.assertRaises(SystemExit):
                    rigmod.main()
                sys.argv = argv + ["--override", "judged from 3/take-save.json by hand"]
                self.assertEqual(rigmod.main(), 0)
            finally:
                sys.argv = saved
            with open(os.path.join(folder, "verdicts.json"), encoding="utf-8") as handle:
                self.assertEqual(json.load(handle)["3.1"]["override"], "judged from 3/take-save.json by hand")

    def test_publish_copies_text_and_small_pngs_never_a_wav(self):
        with tempfile.TemporaryDirectory() as folder, tempfile.TemporaryDirectory() as copy:
            rigmod, r = self.rig(folder)
            r.verdict("3.1", "PASSED", "saw it", "3/a.json")
            os.makedirs(os.path.join(folder, "3"))
            for name, size in (("a.json", 10), ("take.wav", 10), ("shot.png", 100), ("big.png", 300 * 1024)):
                with open(os.path.join(folder, "3", name), "wb") as handle:
                    handle.write(b"x" * size)
            os.environ["STRATA_RIG_COPY"] = copy
            try:
                r.publish(3)
            finally:
                del os.environ["STRATA_RIG_COPY"]
            self.assertTrue(os.path.exists(os.path.join(copy, "RESULTS.md")))
            self.assertEqual(sorted(os.listdir(os.path.join(copy, "evidence", "3"))), ["a.json", "shot.png"])
            # the bookkeeping beside the sections goes too: what RESULTS.md is made from
            self.assertTrue(os.path.exists(os.path.join(copy, "evidence", "verdicts.json")))
            self.assertTrue(os.path.exists(os.path.join(copy, "evidence", "rig.log")))


class Judges(unittest.TestCase):
    """Each step's verdict, computed from its evidence (judge.py)."""

    def test_3_1_needs_saving_then_saved_on_the_screen(self):
        good = {"console_coverage": observed_consoles(), "take_status": "loaded", "saves": ["x-buf8.wav"],
                "flashes": ["seen=0.00:hints:none|0.52:hints:saving_buf_8|0.61:hints:saved_buf_8"]}
        self.assertEqual(judge.take_save(good)[0], "PASSED")
        self.assertEqual(judge.take_save(dict(good, flashes=["seen=0.61:hints:saved_buf_8"]))[0], "FAILED")
        self.assertEqual(judge.take_save(dict(good, flashes=[]))[0], "FAILED")

    def test_3_2_holds_the_pitch_to_what_the_drift_lets_it_resolve(self):
        out = {"console_coverage": observed_consoles(), "tone44": {"dominant_hz": 440.07}, "tone48": {"dominant_hz": 441.6}}
        verdict, what = judge.pitch(out)
        self.assertEqual(verdict, "PASSED")
        self.assertIn("1.5 %", what)
        self.assertEqual(judge.pitch(dict(out, tone44={"dominant_hz": 479.0}))[0], "FAILED")

    def test_3_3_is_not_yet_while_the_midi_half_is_undone(self):
        out = {"console_coverage": observed_consoles(), "save_polled_done_s": 0.94, "gaps": ["at_s=1.2 max_ms=18.5 wakes=390"],
               "flashes": ["seen=0.00:hints:none|0.33:hints:saving_buf_6|1.27:hints:saved_buf_6"],
               "e2_turns_during_save": ["1:6>7", "1:7>6", "0:6>7"]}
        verdict, what = judge.long_save(out)
        self.assertEqual(verdict, "NOT YET")
        self.assertIn("MIDI", what)
        self.assertEqual(judge.long_save(dict(out, save_polled_done_s=30.0))[0], "FAILED")
        self.assertEqual(judge.long_save(dict(out, e2_turns_during_save=["1:6>6"]))[0], "FAILED")
        # the long file (#6: 60 s or more) must be what was saved, and the encoder turned enough times while it ran
        turns = ["1:%d>%d" % (n, n + 1) for n in range(6)] + ["0:6>7"]
        midi = {"sent": 10, "answered": 10}
        whole = dict(out, loaded=[60.0, "loaded"], e2_turns_during_save=turns, midi_during_save=midi)
        self.assertEqual(judge.long_save(whole)[0], "PASSED", judge.long_save(whole)[1])
        verdict, what = judge.long_save(dict(whole, loaded=[16.0, "loaded"]))
        self.assertEqual(verdict, "NOT YET", what)
        self.assertIn("the slot held 16 s of the long file (60 s or more needed)", what)
        self.assertEqual(judge.long_save({k: v for k, v in whole.items() if k != "loaded"})[0], "NOT YET")
        verdict, what = judge.long_save(dict(whole, e2_turns_during_save=turns[:2] + ["0:6>7"]))
        self.assertEqual(verdict, "NOT YET", what)
        self.assertIn("2 turns while the save ran (5 needed)", what)

    def test_3_3_needs_five_observed_turns_while_the_save_is_pending(self):
        out = {"console_coverage": observed_consoles(), "save_polled_done_s": 1.05, "loaded": [60.0, "loaded"],
               "gaps": ["at_s=1.2 max_ms=13.5 wakes=390"],
               "flashes": ["seen=0.00:hints:none|0.33:hints:saving_buf_6|1.27:hints:saved_buf_6"],
               "midi_during_save": {"sent": 10, "answered": 10}}
        turns = ["1:6>5", "1:5>4", "1:4>3", "1:3>4", "1:4>3"]
        for observed in ([], ["0:6>5"], turns[:4]):
            with self.subTest(observed=observed):
                self.assertEqual(judge.long_save(dict(out, e2_turns_during_save=observed))[0], judge.NOT_YET)
        self.assertEqual(judge.long_save(dict(out, e2_turns_during_save=turns))[0], judge.PASSED)
        self.assertEqual(judge.long_save(dict(out, e2_turns_during_save=["1:6>6"]))[0], judge.FAILED)

    def test_3_4_names_every_fault_its_scan_holds(self):
        out = {"console_coverage": observed_consoles(), "before": {"6": "loaded", "7": "loaded", "1": "empty"},
               "after": {"6": "loaded", "7": "loaded", "1": "empty"},
               "seconds_before": {"6": "60.0", "7": "20.0", "1": "0"},
               "seconds_after": {"6": "60.0", "7": "20.0", "1": "0"},
               "setup_texts": ["buffers: 2 restored"],
               "faults": [["sclang-1.txt", "server failure",
                           "FAILURE IN SERVER /s_new Group 1115 not found " + judge.PROBE_SAW_1386]]}
        verdict, what = judge.restored(out)
        self.assertEqual(verdict, "PASSED")
        self.assertIn("/s_new Group 1115 not found", what)
        self.assertIn("#1386", what)
        unconfirmed = dict(out, faults=[["sclang-1.txt", "server failure", "FAILURE IN SERVER /s_new Group 1115 not found"]])
        self.assertEqual(judge.restored(unconfirmed)[0], "FAILED")
        self.assertEqual(judge.restored(dict(out, setup_texts=["buffers: 1 restored"]))[0], "FAILED")
        # in the step the slots are numbers (JSON makes them strings on disk)
        as_numbers = {k: {int(s): v for s, v in out[k].items()} for k in ("before", "after", "seconds_before", "seconds_after")}
        self.assertEqual(judge.restored(dict(out, **as_numbers))[0], "PASSED")

    def test_3_4_is_not_done_unless_slots_6_and_7_held_audio_before_and_each_comes_back_its_length(self):
        out = {"console_coverage": observed_consoles(), "before": {"6": "loaded", "7": "loaded", "1": "empty"},
               "after": {"6": "loaded", "7": "loaded", "1": "empty"},
               "seconds_before": {"6": "60.0", "7": "20.0", "1": "0"},
               "seconds_after": {"6": "60.0", "7": "20.0", "1": "0"},
               "setup_texts": ["buffers: 2 restored"], "faults": []}
        self.assertEqual(judge.restored(out)[0], judge.PASSED)
        empty = {"before": {"6": "empty", "7": "empty"}, "after": {"6": "empty", "7": "empty"},
                 "seconds_before": {"6": "0", "7": "0"}, "seconds_after": {"6": "0", "7": "0"},
                 "setup_texts": ["buffers: 0 restored"], "faults": []}
        self.assertEqual(judge.restored(empty)[0], judge.NOT_DONE)  # nothing to restore: no check made (#1407)
        one = dict(out, before={"6": "loaded", "7": "empty", "1": "empty"}, after={"6": "loaded", "7": "empty", "1": "empty"},
                   setup_texts=["buffers: 1 restored"])
        self.assertEqual(judge.restored(one)[0], judge.NOT_DONE)  # the step's two slots not both set up
        shorter = dict(out, seconds_after={"6": "16.0", "7": "20.0", "1": "0"})
        verdict, what = judge.restored(shorter)
        self.assertEqual(verdict, judge.FAILED)
        self.assertIn("6", what)
        # "loaded" at 0 s before the reload is no audio held: nothing shown restored
        hollow = dict(out, seconds_before={"6": "0", "7": "0", "1": "0"}, seconds_after={"6": "0", "7": "0", "1": "0"})
        verdict, what = judge.restored(hollow)
        self.assertEqual(verdict, judge.NOT_DONE, what)
        self.assertIn("held 0 s", what)
        # audio before, back "loaded" at 0 s: a failure
        verdict, what = judge.restored(dict(out, seconds_after={"6": "0", "7": "20.0", "1": "0"}))
        self.assertEqual(verdict, judge.FAILED, what)
        # the lengths after not recorded: a check not made, never a failure
        unread = {k: v for k, v in out.items() if k != "seconds_after"}
        self.assertEqual(judge.restored(unread)[0], judge.NOT_DONE)

    def first_run_report(self):
        changes = [{"t": 2, "scene": 1, "name": "low tide", "fading": False}]
        t = 2
        for scene in (2, 3, 4, 5, 6, 1):
            changes.append({"t": t + 20, "scene": scene - 1 or 6, "name": "x", "fading": True})
            changes.append({"t": t + 26, "scene": scene, "name": "low tide" if scene == 1 else "x", "fading": False})
            t += 26
        return {"console_coverage": observed_consoles(), "init_s": 2.3, "sound_s": 3.05, "header_texts": ["tide", "MAIN"],
                "scenes_texts": ["seq", "on"], "changes": changes, "landings": [1, 2, 3, 4, 5, 6, 1],
                "dwell_s": [26] * 6, "fades_s": [6] * 6, "console_faults": [],
                "near_changes": [{"clicks": [[], []], "dropouts": [[], []], "zero_runs": [[], []]}] * 13,
                "polls": [{"t": 1, "scene": "0", "fading": "false", "running": "0000000"}]
                + [{"t": t, "scene": "1", "fading": "false", "running": "1110000"} for t in range(2, 22)]
                + [{"t": 22, "scene": "2", "fading": "true", "running": "1111111"}],
                "starts": {"order": [[1, 0.0], [2, 0.0], [3, 0.0]], "spread_s": 0.0, "later": [[4, 26.0]],
                           "window_s": 5.0},
                "first_run_set": "tide", "first_scene_active": "1110000"}

    def test_17_1_is_a_proxy_while_the_drift_at_a_change_is_unmeasured(self):
        verdict, what = judge.first_run(self.first_run_report())
        self.assertEqual(verdict, "PROXY")
        self.assertIn("drift", what)

    def test_17_1_fails_on_a_measured_part(self):
        report = self.first_run_report()
        report["near_changes"] = report["near_changes"][:1] + [
            {"clicks": [[[0.2, 0.3]], []], "dropouts": [[], []], "zero_runs": [[], []]}]
        self.assertEqual(judge.first_run(report)[0], "FAILED")
        self.assertEqual(judge.first_run(dict(self.first_run_report(), landings=[1, 2, 3]))[0], "FAILED")
        late = dict(self.first_run_report(), starts={"order": [[1, 0.0], [2, 0.0], [3, 1.5]], "spread_s": 1.5})
        self.assertEqual(judge.first_run(late)[0], "FAILED")

    def test_17_1_counts_a_first_scene_voice_that_starts_late_or_never(self):
        # #1801: voices 1 and 2 first, the rest more than START_WINDOW_S later (or never), is 17.1's fault
        report = self.first_run_report()
        lines = ["rig-voiceon 0 100.00", "rig-voiceon 1 100.01"] + ["rig-voiceon %d 106.00" % v for v in range(2, 7)]
        verdict, what = judge.first_run(dict(report, starts=section17.voice_starts(lines)))
        self.assertEqual(verdict, judge.FAILED, what)
        self.assertIn("voices 3, 4, 5, 6, 7 started 6.0 s after the first", what)
        # a voice the first scene ran (polled running on scene 1) with no start within the window
        running = [dict(poll, running="1111000") if poll["scene"] == "1" else poll for poll in report["polls"]]
        verdict, what = judge.first_run(dict(report, polls=running))
        self.assertEqual(verdict, judge.FAILED, what)
        self.assertIn("voice 4 of the first scene did not start within 5 s of the first", what)
        # a later scene's voice (after the shortest dwell) is not late
        self.assertEqual(judge.first_run(report)[0], judge.PROXY)
        self.assertEqual(judge.first_run(dict(report, starts=dict(report["starts"], later=[[5, 16.0]])))[0],
                         judge.PROXY)

    def test_17_1_expects_the_voices_the_installed_set_s_first_scene_runs(self):
        # review of #1801: a voice Lua never marked running is still one the first scene runs, by the installed
        # first-run set's own scene 1 (`first_scene_active`); unread, the order is a check not made
        report = self.first_run_report()
        polls = [dict(poll, running="1100000") if poll["scene"] == "1" else poll for poll in report["polls"]]
        never = dict(report, polls=polls, starts={"order": [[1, 0.0], [2, 0.0]], "spread_s": 0.0, "later": [],
                                                  "window_s": 5.0})
        verdict, what = judge.first_run(never)
        self.assertEqual(verdict, judge.FAILED, what)
        self.assertIn("voice 3 of the first scene did not start within 5 s of the first", what)
        for recorded in (None, "", "111", "11100002", 1110000, ["1", "1", "1", "0", "0", "0", "0"]):
            with self.subTest(recorded=recorded):
                verdict, what = judge.first_run(dict(report, first_scene_active=recorded))
                self.assertEqual(verdict, judge.NOT_YET, what)
                self.assertIn("the voices the first scene runs not read from the installed set", what)
        self.assertEqual(judge.first_run(report)[0], judge.PROXY)

    def test_17_1_with_the_voice_order_unread_is_not_yet(self):
        # #1801: the voice order is measured, so its absence is a check not made, never a stand-in pass
        report = self.first_run_report()
        for starts in (None, {"order": [[1, 0.0]]}, {"order": [[1, 0.0]], "spread_s": "0.0"}, {"spread_s": 0.0},
                       "starts"):
            with self.subTest(starts=starts):
                verdict, what = judge.first_run(dict(report, starts=starts))
                self.assertEqual(verdict, judge.NOT_YET, what)
                self.assertIn("voice order not read", what)
        for polls in (None, [], [{"t": 1, "scene": "0", "fading": "false", "running": "0000000"}],
                      [{"t": 2, "scene": "1", "fading": "false"}]):
            with self.subTest(polls=polls):
                verdict, what = judge.first_run(dict(report, polls=polls))
                self.assertEqual(verdict, judge.NOT_YET, what)
                self.assertIn("the voices the first scene runs not read", what)
        # a measured fault still fails with the order unread
        verdict, what = judge.first_run(dict(report, starts=None, landings=[1, 2, 3]))
        self.assertEqual(verdict, judge.FAILED, what)

    def test_17_2_needs_the_scene_held_unfading_from_before_the_turn(self):
        out = {"console_coverage": observed_consoles(2), "before": {"scene": "4", "fading": "false"}, "stopped": {"scene": "4", "fading": "false"},
               "held_40s": ["4"] * 40, "seq_param": "0",
               "after_load_scene": {"scene": "1", "fading": "false", "name": "loop"},
               "loaded_sets": ["cuts"], "first_scene_name": "loop",
               "reload_status": {"first_run": "none"}, "reload_factory_lines": []}
        self.assertEqual(judge.tour_stop(out)[0], "PASSED")
        moving = dict(out, stopped={"scene": "5", "fading": "true"}, held_40s=["5"] * 40)
        self.assertEqual(judge.tour_stop(moving)[0], "FAILED")
        fading_before = dict(out, before={"scene": "4", "fading": "true"})
        self.assertEqual(judge.tour_stop(fading_before)[0], "FAILED")

    def test_17_2_fails_unless_cuts_was_loaded_and_ends_on_its_own_first_scene(self):
        out = {"console_coverage": observed_consoles(2), "before": {"scene": "1", "fading": "false"}, "stopped": {"scene": "1", "fading": "false"},
               "held_40s": ["1"] * 40, "seq_param": "0",
               "after_load_scene": {"scene": "1", "fading": "false", "name": "loop"},
               "loaded_sets": ["cuts"], "first_scene_name": "loop",
               "reload_status": {"first_run": "none"}, "reload_factory_lines": []}
        self.assertEqual(judge.tour_stop(out)[0], judge.PASSED)
        # the tour stopped on scene 1 and no set loaded (#1409)
        self.assertEqual(judge.tour_stop(dict(out, loaded_sets=[]))[0], judge.FAILED)
        self.assertEqual(judge.tour_stop(dict(out, loaded_sets=["tide"]))[0], judge.FAILED)  # another set
        wrong_scene = dict(out, after_load_scene={"scene": "1", "fading": "false", "name": "drift"})
        self.assertEqual(judge.tour_stop(wrong_scene)[0], judge.FAILED)  # scene 1 of another set
        # a check not made (the name unread, the console's lines not saved) is NOT YET, never FAILED
        for change in ({"first_scene_name": None}, {"loaded_sets": None}):
            unread = dict(out, **change)
            if "loaded_sets" in change:
                del unread["loaded_sets"]
            verdict, what = judge.tour_stop(unread)
            self.assertEqual(verdict, judge.NOT_YET, (change, what))
            self.assertIn("rerun `step tour_stop`", what)
        self.assertEqual(judge.tour_stop(dict(out, first_scene_name=None, loaded_sets=["tide"]))[0], judge.FAILED)

    def test_17_2_finds_cuts_in_setup_s_list_by_its_key(self):
        reply = "rig-set 1 chime\nrig-set 2 mirror\nrig-set 3 tide\nrig-set 4 cuts\n"
        self.assertEqual(section17.list_turns(reply, "cuts"), 3)  # from the list's top
        self.assertEqual(section17.list_turns(reply, "chime"), 0)
        with self.assertRaises(Exception):
            section17.list_turns(reply, "nothing")

    def test_a_set_s_load_is_read_from_the_scenes_line(self):
        lines = ["1796246558.499 scenes loaded from /home/we/dust/code/strata/factory/tide/set.scenes.data",
                 "something else", "scenes loaded from /home/we/dust/data/strata/scenes.data",
                 "1796246600.1 scenes loaded from /home/we/dust/code/strata/factory/cuts/set.scenes.data"]
        self.assertEqual(judge.loaded_sets(lines), ["tide", "cuts"])
        self.assertEqual(judge.loaded_sets([]), [])

    def test_17_3_compares_the_data_folder_s_checksums_before_and_after(self):
        sums = {"scenes.data": "aa", "buffers.data": "bb"}
        out = {"kept_left": [], "status": {"first_run": "none"}, "sums_set_aside": sums, "sums_restored": dict(sums)}
        self.assertEqual(judge.restore(out)[0], "PASSED")
        self.assertEqual(judge.restore(dict(out, sums_restored={"scenes.data": "zz", "buffers.data": "bb"}))[0],
                         "FAILED")
        # the checksums before set-aside not recorded: nothing compared, so NOT YET with what to rerun
        verdict, what = judge.restore(dict(out, sums_set_aside=None))
        self.assertEqual(verdict, judge.NOT_YET, what)
        self.assertIn("rerun `step first_run`", what)
        self.assertEqual(judge.restore(dict(out, sums_set_aside=None, kept_left=["x"]))[0], judge.FAILED)

    def each_set_out(self):
        scene = {"silent": False, "rms_db": [-20.0, -21.0], "peak_db": [-9.5, -10.0], "flat_tops": [0, 0],
                 "clicks": [0, 0], "dropouts": [0, 0], "zero_runs": [0, 0]}
        entry = {"console_coverage": observed_consoles(), "faults": [], "scenes": [1, 2],
                 "patterns_on": "true", "still": {n:dict(scene, capture=[{"scene":str(n),"patterns":"false"}]*2) for n in (1, 2)},
                 "steps": {1: scene, 2: scene}}
        out = {key: dict(entry, console=["scenes loaded from /home/we/dust/code/strata/factory/%s/set.scenes.data" % key],
                         first_scene_name=key + " one", ends_on={"scene": "1", "name": key + " one"})
               for key in ("tide", "cuts", "mirror", "chime")}
        out["cuts"] = dict(out["cuts"], console_coverage=observed_consoles(2), install={"second_copied_nothing": True})
        return out

    def test_17_4_fails_unless_each_set_was_loaded_and_ends_on_its_own_first_scene(self):
        self.assertNotEqual(judge.each_set({"Pi 4": self.each_set_out()})["17.4"][0], judge.FAILED)
        for change in ({"console": []}, {"ends_on": {"scene": "1", "name": "cuts one"}}):
            out = self.each_set_out()
            out["mirror"] = dict(out["mirror"], **change)
            verdict, what = judge.each_set({"Pi 4": out})["17.4"]
            self.assertEqual(verdict, judge.FAILED, change)
            self.assertIn("mirror", what)

    def test_17_3_without_the_checksums_after_the_restore_or_strata_s_status_is_not_yet(self):
        out = {"sums_set_aside": {"scenes.data": "a", "buffers.data": "b"},
               "sums_restored": {"scenes.data": "a", "buffers.data": "b"}, "kept_left": [],
               "status": {"first_run": "none"}}
        self.assertEqual(judge.restore(out)[0], judge.PASSED)
        for field in ("sums_restored", "status"):
            verdict, what = judge.restore({k: v for k, v in out.items() if k != field})
            self.assertEqual(verdict, judge.NOT_YET, (field, what))
            self.assertIn("rerun `step restore`", what)
        self.assertEqual(judge.restore(dict(out, sums_restored={"scenes.data": "c", "buffers.data": "b"}))[0],
                         judge.FAILED)

    def test_17_4_from_evidence_older_than_a_field_it_reads_is_not_yet(self):
        # a check not made (a field the evidence predates, or a name not read) is NOT YET with what to rerun,
        # as 3.4's lengths before the reload are; a fault the same evidence does show still fails
        for key, value in (("first_scene_name", None), ("first_scene_name", "drop"), ("console", "drop"),
                           ("patterns_on", "drop")):
            out = self.each_set_out()
            entry = dict(out["mirror"])
            if value == "drop":
                del entry[key]
            else:
                entry[key] = value
            out["mirror"] = entry
            verdict, what = judge.each_set({"Pi 4": out, "CM3 proxy": self.cm3_out()})["17.4"]
            self.assertEqual(verdict, judge.NOT_YET, (key, value, what))
            self.assertIn("rerun `step each_set`", what)
            self.assertIn("mirror", what)
            out["tide"] = dict(out["tide"], ends_on={"scene": "2", "name": "x"})
            self.assertEqual(judge.each_set({"Pi 4": out, "CM3 proxy": self.cm3_out()})["17.4"][0], judge.FAILED)
        out = self.each_set_out()
        out["cuts"] = {k: v for k, v in out["cuts"].items() if k != "install"}
        self.assertEqual(judge.each_set({"Pi 4": out, "CM3 proxy": self.cm3_out()})["17.4"][0], judge.NOT_YET)
        for key in ("freeze_modes_hold", "tier"):
            cm3 = self.cm3_out()
            cm3["mirror"] = {k: v for k, v in cm3["mirror"].items() if k != key}
            verdict, what = judge.each_set({"Pi 4": self.each_set_out(), "CM3 proxy": cm3})["17.4"]
            self.assertEqual(verdict, judge.NOT_YET, (key, what))
        self.assertEqual(judge.each_set({"Pi 4": self.each_set_out(), "CM3 proxy": self.cm3_out()})["17.4"][0],
                         judge.PROXY)

    def cm3_out(self):
        # Every set's refusal scan was read, including those with no refusals.
        out = {key: dict(entry, tier="standard", cpu_limited=True, refused=[])
               for key, entry in self.each_set_out().items()}
        out["mirror"]["freeze_modes_hold"] = True
        return out

    def test_judge_each_set_judges_again_from_every_tier_s_saved_file(self):
        import tempfile

        class Stand:
            def __init__(self, folder):
                self.base, self.given = folder, []

            def folder(self, section):
                path = os.path.join(self.base, section)
                os.makedirs(path, exist_ok=True)
                return path

            counting = None

            def read_json(self, name, default):
                return default

            def verdict(self, item, verdict, what, evidence=None, judged_from=None, kept=None):
                self.given.append((item, verdict, evidence))

        with tempfile.TemporaryDirectory() as folder:
            stand = Stand(folder)
            for slug, evidence in (("pi4", self.each_set_out()), ("cm3-proxy", self.cm3_out())):
                with open(os.path.join(stand.folder("17"), "each-set-%s.json" % slug), "w") as handle:
                    json.dump(evidence, handle)
            section17.judge_each_set(stand)
        items = {item: (verdict, evidence) for item, verdict, evidence in stand.given}
        self.assertEqual(set(items), {"17.4", "17.6", "17.7"})
        self.assertEqual(items["17.4"][0], judge.PROXY)
        self.assertIn("17/each-set-cm3-proxy.json", items["17.4"][1])

    def test_17_4_with_one_tier_done_is_not_yet_and_a_fault_fails_it(self):
        verdicts = judge.each_set({"Pi 4": self.each_set_out()})
        self.assertEqual(verdicts["17.4"][0], "NOT YET")
        self.assertIn("Pi 4", verdicts["17.4"][1])
        broken = self.each_set_out()
        broken["mirror"] = dict(broken["mirror"], ends_on={"scene": "3"})
        self.assertEqual(judge.each_set({"Pi 4": broken})["17.4"][0], "FAILED")
        cm3 = self.cm3_out()
        both = judge.each_set({"Pi 4": self.each_set_out(), "CM3 proxy": cm3})
        self.assertEqual(both["17.4"][0], "PROXY")

    def test_17_4_s_cm3_half_fails_when_the_proxy_did_not_hold(self):
        for change in ({"tier": "high"}, {"cpu_limited": False}, {"refused": ["factory: tide: the line for x is refused"]}):
            cm3 = self.cm3_out()
            cm3["tide"] = dict(cm3["tide"], **change)
            self.assertEqual(judge.each_set({"Pi 4": self.each_set_out(), "CM3 proxy": cm3})["17.4"][0], "FAILED", change)

    def test_17_4_distinguishes_unread_cm3_refusals_from_an_empty_scan(self):
        pi4 = self.each_set_out()
        for key in self.cm3_out():
            with self.subTest(key=key):
                cm3 = self.cm3_out()
                cm3[key].pop("refused", None)
                verdict, what = judge.each_set({"Pi 4": pi4, "CM3 proxy": cm3})["17.4"]
                self.assertEqual(verdict, judge.NOT_YET, what)
                self.assertIn("CM3 proxy %s: load refusals not read" % key, what)
        cm3 = self.cm3_out()
        cm3["tide"]["refused"] = None
        result = judge.each_set({"Pi 4": pi4, "CM3 proxy": cm3})["17.4"]
        self.assertEqual(result[0], judge.NOT_YET, result[1])

        cm3["tide"]["refused"] = []
        result = judge.each_set({"Pi 4": pi4, "CM3 proxy": cm3})["17.4"]
        self.assertEqual(result[0], judge.PROXY, result[1])

    def test_17_4_blank_or_unread_cm3_refusal_entries_leave_the_scan_unread(self):
        pi4 = self.each_set_out()
        for refused in ([None], [""], ["  "], [False], {}):
            with self.subTest(refused=refused):
                cm3 = self.cm3_out()
                cm3["tide"]["refused"] = refused
                verdict, what = judge.each_set({"Pi 4": pi4, "CM3 proxy": cm3})["17.4"]
                self.assertEqual(verdict, judge.NOT_YET, what)
                self.assertIn("CM3 proxy tide: load refusals not read", what)

    def test_17_4_observed_cm3_refusal_fails_even_when_other_evidence_was_unread(self):
        line = "factory: tide: the line for v1_x is refused (no param)"
        pi4 = self.each_set_out()
        for refused in ([line], [None, "", line]):
            with self.subTest(refused=refused):
                cm3 = self.cm3_out()
                cm3["tide"]["refused"] = refused
                cm3["cuts"].pop("refused", None)
                verdict, what = judge.each_set({"Pi 4": pi4, "CM3 proxy": cm3})["17.4"]
                self.assertEqual(verdict, judge.FAILED, what)
                self.assertIn("refused %s" % [line], what)

    def test_a_set_s_refused_and_skipped_lines_are_picked_from_its_console(self):
        lines = ["factory: loaded tide", "factory: tide: the line for v1_x is refused (no param)",
                 "factory: cuts: a.wav is missing from the set; its slot line is skipped", "factory: tide not loaded: why"]
        self.assertEqual(section17.refused_lines(lines), lines[1:])

    def test_a_peak_above_the_limiter_s_ceiling_is_a_scene_problem(self):
        # nothing after \strataMaster's 0.95 limiter can raise a sample (the tanh
        # only lowers it): a full-scale sample at Strata's output is not the music
        scene = self.each_set_out()["tide"]["still"][1]
        self.assertEqual(judge.scene_problems(scene), [])
        self.assertTrue(judge.scene_problems(dict(scene, peak_db=[0.0, -10.0])))

    def test_17_6_fails_on_the_limiter_at_its_ceiling_or_a_silent_scene(self):
        out = self.each_set_out()
        self.assertEqual(judge.each_set({"Pi 4": out})["17.6"][0], "NOT YET")
        loud = dict(out["chime"]["still"][1], flat_tops=[12, 0])
        out["chime"] = dict(out["chime"], still={1: loud, 2: loud})
        self.assertEqual(judge.each_set({"Pi 4": out})["17.6"][0], "FAILED")

    def test_17_6_and_17_7_fail_under_the_proxy_when_only_the_cm3_stand_in_has_the_fault(self):
        cm3 = self.cm3_out()
        peak = dict(cm3["tide"]["still"][1], peak_db=[0.0, -0.0])
        cm3["tide"] = dict(cm3["tide"], still={1: peak, 2: peak}, steps={1: peak, 2: peak})
        verdicts = judge.each_set({"Pi 4": self.each_set_out(), "CM3 proxy": cm3})
        for item in ("17.6", "17.7"):
            self.assertEqual(verdicts[item][0], "FAILED")
            self.assertTrue(verdicts[item][1].startswith(judge.UNDER_PROXY + ": "), verdicts[item][1])
            self.assertIn("CM3 proxy tide scene 1", verdicts[item][1])
        # the same fault on the Pi 4 itself is a finding of the real device
        pi4 = self.each_set_out()
        pi4["tide"] = dict(pi4["tide"], still={1: peak, 2: peak})
        verdict = judge.each_set({"Pi 4": pi4, "CM3 proxy": self.cm3_out()})["17.6"]
        self.assertEqual(verdict[0], "FAILED")
        self.assertFalse(verdict[1].startswith(judge.UNDER_PROXY), verdict[1])

    def test_17_6_and_17_7_stay_not_yet_while_their_unmeasured_parts_are_owed(self):
        verdicts = judge.each_set({"Pi 4": self.each_set_out(), "CM3 proxy": self.cm3_out()})
        self.assertEqual(verdicts["17.6"][0], "NOT YET")
        self.assertIn("#1350", verdicts["17.6"][1])
        self.assertEqual(verdicts["17.7"][0], "NOT YET")
        self.assertIn("chord change", verdicts["17.7"][1])
        self.assertIn("restart", verdicts["17.7"][1])

    def test_6_1_says_its_own_requirement_held_and_that_the_failure_is_1388_s_xruns(self):
        verdict, what = judge.soak(dict(self.soak_summary(), xruns={"strata": 42, "rig": 0}))
        self.assertEqual(verdict, "FAILED")
        self.assertTrue(what.startswith("#6's own requirement for this row, that sclang never crashes, held (one pid "
                                        "each, no console fault, every listen sounding); the FAILED is #1388's xruns "
                                        "alone: 42 xruns of Strata's own"), what)

    def test_17_8_workloads_belong_to_each_boards_socket_lifetime(self):
        import copy
        boards = {}
        for i, board in enumerate(("Pi 4", "factory norns")):
            source = {"commit": "a"*40, "model": ("Raspberry Pi 4 Model B" if i == 0 else "Raspberry Pi Compute Module 3 Plus"), "boot": "12345678-1234-1234-1234-%012d" % i,
                      "DF16": "100", "DF20": "102"}
            events = [{"event": event, "df20_rise": 0, "observed": True}
                      for event in ("buffer load", "buffer save", "freezes", "scene changes")]
            events[0]["loaded"] = dict(number=2, prior=1, seconds=8.0, status="loaded", requested="/rig/long.wav",
                                       path="/rig/long.wav", tracked=2)
            events[1].update(requested="/home/we/dust/audio/strata/new-buf8-2.wav",
                             saved=["dust/audio/strata/new-buf8-2.wav"])
            events[2]["freeze"] = dict(tier="standard", active=True, voice=["none","holdSynth","none"])
            events[3]["landed"] = ["2","3","1"]
            events.append({"event": "recording", "df20_rise": 0, "take": {"number": 2, "states": ["recording", "ended"]}})
            boards[board] = {"source": source, "counts": {"DF16": 0, "DF20": 0},
                             "workload": {"source": source.copy(), "events": events, "synced_lines": []}}
        summary = {"commit":"a"*40,"boards": boards}
        self.assertEqual(judge.lost_replies_report(summary)[0], judge.PASSED)
        for idx, key, value in ((0,"path","/rig/old.wav"), (0,"tracked",1),
                                (2,"active",False), (2,"voice",["none","none","none"]), (2,"tier","high")):
            rejected = copy.deepcopy(summary)
            event = rejected["boards"]["Pi 4"]["workload"]["events"][idx]
            event["loaded" if idx == 0 else "freeze"][key] = value
            self.assertEqual(judge.lost_replies_report(rejected)[0], judge.NOT_YET)
        high = copy.deepcopy(summary)
        high["boards"]["Pi 4"]["workload"]["events"][2]["freeze"].update(tier="high", reverb=["0","1","0"])
        self.assertEqual(judge.lost_replies_report(high)[0], judge.PASSED)
        mixed_builds = copy.deepcopy(summary)
        factory = mixed_builds["boards"]["factory norns"]
        factory["source"]["commit"] = factory["workload"]["source"]["commit"] = "b"*40
        self.assertEqual(judge.lost_replies_report(mixed_builds)[0], judge.NOT_YET)
        different_save = copy.deepcopy(summary)
        different_save["boards"]["Pi 4"]["workload"]["events"][1]["requested"] = "/home/we/dust/audio/strata/other-buf8.wav"
        self.assertEqual(judge.lost_replies_report(different_save)[0], judge.NOT_YET)
        for i in range(5):
            partial = copy.deepcopy(summary)
            del partial["boards"]["Pi 4"]["workload"]["events"][i]
            self.assertEqual(judge.lost_replies_report(partial)[0], judge.NOT_YET)
        for change in ({"commit": "b"*40}, {"DF16": "101"}):
            mixed = copy.deepcopy(summary)
            mixed["boards"]["factory norns"]["workload"]["source"].update(change)
            self.assertEqual(judge.lost_replies_report(mixed)[0], judge.NOT_YET)
        boards["Pi 4"]["workload"]["events"][1]["df20_rise"] = 2
        del boards["factory norns"]
        self.assertEqual(judge.lost_replies_report(summary)[0], judge.FAILED)

    def test_factory_scene_listens_required(self):
        sets = self.each_set_out()
        tiers = {"Pi 4": sets, "CM3 proxy": self.cm3_out()}
        wrong = self.each_set_out()
        wrong["cuts"]["still"][2] = dict(wrong["cuts"]["still"][2], capture=[
            {"scene":"1","patterns":"false"}, {"scene":"1","patterns":"false"}])
        self.assertEqual(judge.each_set(dict(tiers, **{"Pi 4":wrong}))["17.4"][0], judge.NOT_YET)
        wrong["cuts"]["still"][2]["silent"] = True
        self.assertEqual(judge.each_set(dict(tiers, **{"Pi 4":wrong}))["17.4"][0], judge.NOT_YET)
        del wrong["cuts"]["still"][2]["capture"]
        self.assertEqual(judge.each_set(dict(tiers, **{"Pi 4":wrong}))["17.4"][0], judge.NOT_YET)
        del sets["cuts"]["still"][2]
        self.assertEqual(judge.each_set(tiers)["17.4"][0], judge.NOT_YET)
        sets["cuts"]["still"][1]["silent"] = True
        self.assertEqual(judge.each_set(tiers)["17.4"][0], judge.FAILED)

    def test_factory_restore_directory_observation(self):
        original = {"status":{"first_run":"none"}, "sums_set_aside":{"a":"x"}, "sums_restored":{"a":"x"}}
        import rig, norns
        from unittest.mock import Mock, patch
        with tempfile.TemporaryDirectory() as folder:
            batch = rig.Rig("unused.invalid", folder)
            batch.device = Mock()
            batch.device.ssh.side_effect = norns.RigError("directory unavailable")
            batch.save_json("17","data-sums-set-aside",{"kept":{"a":"x"},"window":"strata-kept-2026-12-06","window_id":"1:2:3"})
            # first_run's window, read before the directory goes (#2146: 17.3 only for first_run's window)
            with patch.object(norns,"open_window_identity",return_value=("strata-kept-2026-12-06","1:2:3")), \
                    patch.object(batch,"device_sh",return_value=(0,"restored")), patch.object(batch,"load_script"), \
                    patch.object(batch,"status",return_value={"first_run":"none"}), patch.object(section17,"scene_names",return_value=[]), \
                    patch.object(section17.time,"sleep"), patch.object(section17,"data_sums",return_value={"a":"changed"}):
                section17.restore(batch)
            self.assertIsNone(batch.read_json("17/restore.json",{})["kept_left"])
            self.assertEqual(batch.read_json("verdicts.json",{})["17.3"]["verdict"],judge.FAILED)
        for kept in ({}, {"kept_left":None}):
            self.assertEqual(judge.restore(dict(original, **kept))[0], judge.NOT_YET)
            self.assertEqual(judge.restore(dict(original, sums_restored={}, **kept))[0], judge.FAILED)

    def test_partial_restored_slot_lengths(self):
        slots = {"6":"loaded","7":"loaded"}
        out = dict(console_coverage=observed_consoles(), before=slots, after=slots, seconds_before={"6":.0078125,"7":20}, setup_texts=["buffers: 2 restored"])
        for lengths, verdict in (({"7":20},judge.NOT_DONE), ({"6":.0078125},judge.NOT_DONE),
                                 ({"6":0,"7":20},judge.FAILED), ({"7":2},judge.FAILED),
                                 ({"6":.0078125,"7":20},judge.PASSED)):
            self.assertEqual(judge.restored(dict(out, seconds_after=lengths))[0],verdict)

    def test_socket_reading_requires_an_unambiguous_kernel_row_per_port(self):
        from unittest.mock import Mock
        batch = Mock()
        batch.this_run.return_value = {"commit":"58aa3225"}
        rows = ("12345678-1234-1234-1234-123456789abc\nRaspberry Pi 4 Model B Rev 1.1\n"
                "0100007F:DF20 453 0\n00000000:DF16 455 3\n")
        batch.device.ssh.return_value = rows
        source, counts = section17.socket_reading(batch)
        self.assertEqual(counts, {"DF16": 3, "DF20": 0})
        self.assertTrue(judge.socket_source(source))
        self.assertEqual(source["DF16"], "455")
        batch.device.ssh.return_value = rows + "00000000:DF20 456 1\n"
        source, counts = section17.socket_reading(batch)
        self.assertEqual(counts, {"DF16":3})
        self.assertFalse(judge.socket_source(source))

    def test_session_summary_never_imports_other_socket_lifetimes_or_console_files(self):
        from unittest.mock import patch
        import rig, rejudge
        with tempfile.TemporaryDirectory() as folder:
            batch = rig.Rig("unused.invalid", folder)
            source = {"model":"Raspberry Pi 4 Model B Rev 1.1","commit":"bbbbbbbb",
                      "boot":"12345678-1234-1234-1234-123456789123","DF20":"432","DF16":"433"}
            batch.write_json_atomic("expected.json", {"commit":source["commit"]})
            batch.write_evidence("6","sclang-010101.txt","1.0 no /synced from the server within 3 s")
            for stale in ({"commit":"aaaaaaaa"}, {"DF20":"431"}):
                work = {"source":dict(source,**stale), "events":[{"event":"recording","df20_rise":9}],
                        "synced_lines":["foreign console line"]}
                batch.save_json("17","session-workload",work)
                with patch.object(section17,"socket_reading",return_value=(source, {"DF16":0,"DF20":0})):
                    section17.lost_replies(batch)
                old = batch.read_json("verdicts.json",{})["17.8"]
                self.assertEqual(old["verdict"],judge.NOT_YET)
                self.assertNotIn("foreign",old["what"]); self.assertNotIn("within 3 s",old["what"])
                rejudge.rejudge(batch,only=["17.8"])
                new = batch.read_json("verdicts.json",{})["17.8"]
                self.assertEqual((old["commit"],old["what"]),(new["commit"],new["what"]))

    def test_17_8_fails_when_sclang_lost_replies(self):
        verdict, what = judge.lost_replies({"Pi 4": {"DF16": 0, "DF20": 22}}, synced_lines=[])
        self.assertEqual(verdict, "FAILED")
        self.assertIn("DF20 22", what)
        verdict, _ = judge.lost_replies({"Pi 4": {"DF16": 0, "DF20": 0}}, synced_lines=[])
        self.assertEqual(verdict, "NOT YET")  # the factory norns' half is still owed

    def test_17_8_needs_a_new_take_observed_starting_and_ending(self):
        counts = {name: {"DF16": 0, "DF20": 0} for name in ("Pi 4", "factory norns")}
        for take in (None, {"number": 4, "states": []}, {"number": 4, "states": ["recording"]},
                     {"number": 4, "states": ["ended"]}, {"number": 4, "states": ["recording", "canceled"]},
                     {"number": None, "states": ["recording", "ended"]}):
            event = {"event": "recording", "take": take, "df20_rise": 0}
            with self.subTest(take=take):
                verdict, what = judge.lost_replies(counts, [], events=[event])
                self.assertEqual(verdict, judge.NOT_YET, what)
                self.assertIn("start and end", what)
        complete = {"event": "recording", "take": {"number": 4, "states": ["recording", "ended"]}, "df20_rise": 0}
        self.assertEqual(judge.lost_replies(counts, [], events=[complete])[0], judge.NOT_YET)

    def test_17_8_distinguishes_zero_socket_counts_from_unread_counts(self):
        good = {"DF16": 0, "DF20": 0}
        event = {"event": "recording", "take": {"number": 4, "states": ["recording", "ended"]}}
        for unread in ({}, {"DF16": 0}, {"DF20": 0}, {"DF16": 0, "DF20": None}, {"DF16": "-1", "DF20": 0}):
            with self.subTest(unread=unread):
                verdict, what = judge.lost_replies({"Pi 4": unread, "factory norns": good}, [], events=[event])
                self.assertEqual(verdict, judge.NOT_YET, what)
                self.assertIn("Pi 4", what.split("owed: ")[1])
        self.assertEqual(judge.lost_replies({"Pi 4": {}, "factory norns": {}}, [], events=[event])[0], judge.NOT_YET)
        self.assertEqual(judge.lost_replies({"Pi 4": good, "factory norns": good}, [], events=[event])[0], judge.NOT_YET)
        self.assertEqual(judge.lost_replies({"Pi 4": {"DF20": 1}, "factory norns": {}}, [], events=[event])[0],
                         judge.FAILED)

    def test_17_8_names_1387_and_each_event_s_drops_and_lost_commands(self):
        events = [{"event": "script reload", "df20_rise": 302, "lua_sent": 900, "sclang_received": 640},
                  {"event": "save", "df20_rise": 0, "lua_sent": 2, "sclang_received": 2}]
        verdict, what = judge.lost_replies({"Pi 4": {"DF16": 0, "DF20": 302}}, [], events=events)
        self.assertEqual(verdict, "FAILED")
        self.assertIn("#1387", what)
        self.assertIn("script reload: DF20 +302, engine commands 640 of 900 received (260 lost)", what)
        self.assertIn("save: DF20 +0, engine commands 2 of 2 received", what)

    def test_soak_replay_uses_the_summarys_own_archived_samples(self):
        import rejudge
        from pathlib import Path
        from rig import Rig
        a = {"commit": "aaaa", "date": "2026-12-03 10:00"}
        b = dict(a, date="2026-12-03 10:05")
        dirty = [{"t": 1, "xruns": 0}, {"t": 2, "xruns": 7}]
        clean = [{"t": 10, "xruns": 0}, {"t": 11, "xruns": 0}]
        summary = {"pids": {name: [1] for name in judge.SOAK_PROCESSES}, "listens": [{"silent": [False]}],
                   "xruns": {"strata": 7, "rig": 0}}
        with tempfile.TemporaryDirectory() as folder:
            r = Rig("offline.invalid", folder)
            r.save_json("6", "soak-samples", dirty, run=a)
            r.save_json("6", "soak", summary, run=a)
            r.save_json("6", "soak-samples", clean, run=b)
            rejudge.rejudge(r, only=["6.1"])
            row = r.read_json("verdicts.json", {})["6.1"]
            self.assertEqual(row["verdict"], judge.FAILED)
            self.assertIn("7 xruns", row["what"])
            saved = next(Path(folder, "6").glob("soak-samples-*.json"))
            self.assertIn(saved.name, row["evidence"])
            saved.unlink()
            rejudge.rejudge(r, only=["6.1"])
            row = r.read_json("verdicts.json", {})["6.1"]
            self.assertEqual(row["verdict"], judge.FAILED)
            self.assertIn("soak-samples", row["what"])

    def test_soak_sample_digest_separates_captures_with_identical_run_metadata(self):
        import rejudge
        import hashlib
        from pathlib import Path
        from rig import Rig
        run = {"commit": "aaaa", "date": "2026-12-03 10:00"}
        with tempfile.TemporaryDirectory() as folder:
            r = Rig("offline.invalid", folder)
            original = r.save_json("6", "soak-samples", [{"t": 1, "xruns": 0}, {"t": 2, "xruns": 7}], run=run)
            r.save_json("6", "soak", {"samples_sha256": hashlib.sha256(Path(original).read_bytes()).hexdigest(),
                                     "pids": {k: [1] for k in judge.SOAK_PROCESSES},
                                     "listens": [{"silent": [False]}]}, run=run)
            r.save_json("6", "soak-samples", [{"t": 10, "xruns": 0}, {"t": 11, "xruns": 0}], run=run)
            rejudge.rejudge(r, only=["6.1"])
            row = r.read_json("verdicts.json", {})["6.1"]
            self.assertEqual(row["verdict"], judge.FAILED)
            self.assertIn("7 xruns", row["what"])

    def test_incomplete_soak_does_not_abort_selected_gate_or_claim_zero_xruns(self):
        import rejudge
        from pathlib import Path
        from rig import Rig
        with tempfile.TemporaryDirectory() as folder:
            r = Rig("offline.invalid", folder)
            r.save_json("6", "soak", {})
            r.save_json("1391", "count-proof", {})
            self.assertEqual(set(rejudge.rejudge(r, only=["6.1", "#1391"])), {"6.1", "#1391"})
            row = r.read_json("verdicts.json", {})["6.1"]
            self.assertEqual(row["verdict"], judge.NOT_YET)
            self.assertNotIn("xruns 0 of Strata", row["what"])
            self.assertIn("soak-samples.json", Path(r.log_path).read_text())
            self.assertIn("xruns 0 of Strata", judge.soak({"xruns": {"strata": 0, "rig": 0, "reads": 2, "failed_reads": 0}})[1])

    def test_an_older_soak_s_windows_ended_3_s_after_the_recording(self):
        self.assertEqual(sections.recording_edges({"recordings": [[10.0, 28.0]]}), [(10.0, 25.0)])
        self.assertEqual(sections.recording_edges({"recordings": [[10.0, 25.0]], "recordings_kind": "start-stop"}),
                         [(10.0, 25.0)])

    def test_the_command_counts_are_zeroed_and_read_in_band_with_the_commands(self):
        # matron's marker goes out before its own count is zeroed, in one chunk,
        # so both sides count the same span (two separate zeroings read 10 apart)
        self.assertLess(section17.LUA_ZERO.index("/rig/zero"), section17.LUA_ZERO.index("_norns.rig_sent = 0"))
        self.assertIn("/rig/read", section17.LUA_READ)
        self.assertIn('"/rig/zero/"', section17.SC_COUNT_ON)
        self.assertEqual(section17.parse_snapshot("x\nrig-result test 330 340\n", "rig-result", "test", 2),
                         ([330, 340], {}))
        self.assertIsNone(section17.parse_snapshot("rig-result nil\n", "rig-result", "test", 2))

    def test_the_drops_are_differenced_between_labeled_readings(self):
        readings = [("start", 1078), ("script reload", 1380), ("save", 1380), ("set load", 1401)]
        self.assertEqual(section17.drop_rises(readings), [("script reload", 302), ("save", 0), ("set load", 21)])

    def test_6_1_names_1388_and_says_sclang_never_crashed_when_only_xruns_fail_it(self):
        verdict, what = judge.soak(dict(self.soak_summary(), xruns={"strata": 12, "rig": 30, "reads": 190, "failed_reads": 0},
                                        rss_growth_kb={"matron_lua": -4060.5999999999985}))
        self.assertEqual(verdict, "FAILED")
        self.assertIn("#1388", what)
        self.assertIn("sclang never crashes, held", what)
        self.assertIn("-4061 KB", what)
        self.assertNotIn("4060.59", what)
        self.assertNotIn("first 4 s", what)  # the window is the measured one (consoles.RECORDER_EDGE_S)
        self.assertIn("charged to the recorder", what)

    def soak_summary(self):
        return {"console_coverage": observed_consoles(), "pids": {"sclang": ["1"], "scsynth": ["2"], "matron": ["3"]}, "faults": [],
                "listens": [{"silent": [False, False], "clicks": [0, 0], "dropouts": [0, 0], "zero_runs": [0, 0]}],
                "xruns": {"strata": 0, "rig": 4, "reads": 190, "failed_reads": 0},
                "events": [{"t": t, "load_s": 4.0, "loaded": [16.0, "loaded"], "save_s": 1.3,
                            "save": {"sent": True, "number": n, "path": "/home/we/dust/audio/strata/x-buf8-%d.wav" % n,
                                     "file": True}} for n, t in enumerate((320, 960, 1600), 1)],
                "minutes": 32.0, "rss_growth_kb": {"matron_lua": 10}}

    def test_the_soak_s_save_counts_only_one_it_saw_pending_and_then_written(self):
        # #2050: Strata refuses some saves at once (never pending, so `pending_saves` reads 0 at the first look),
        # and a failed save leaves pending_saves too; only a save seen pending, ended, and its file there counts
        from unittest.mock import Mock, patch
        path = "/home/we/dust/audio/strata/20261207-120000-buf8.wav"
        for sent, pending, exists, problem in (
                ("sent 3 " + path, ["pending", "pending", "ended"], "true", None),
                ("refused loading", [], None, "save refused: loading"),
                ("refused save queue full", [], None, "save refused: save queue full"),
                ("sent 3 " + path, ["pending", "ended"], "false", "save 3 of buffer 8 failed: no file at " + path),
                ("sent 3 " + path, ["pending"] * 5, None, None)):
            with self.subTest(sent=sent, pending=pending, exists=exists):
                calls, answers = [], iter(pending)

                def lua_value(expression):
                    calls.append(expression)
                    if "save_buffer(8)" in expression:
                        return sent
                    if "pending_saves" in expression:
                        self.assertIn("s.number == 3", expression)
                        return next(answers, "pending")
                    if "util.file_exists" in expression:
                        self.assertIn(path, expression)
                        return exists
                    raise AssertionError(expression)
                rig = Mock()
                rig.device.lua_value.side_effect = lua_value
                with patch("sections.time.sleep"):
                    event = sections.soak_save(rig, polls=5)
                self.assertEqual(sum("save_buffer(8)" in c for c in calls), 1)
                self.assertEqual(event.get("problem"), problem)
                save = event["save"]
                self.assertEqual(save["sent"], sent.startswith("sent"))
                if sent.startswith("sent"):
                    self.assertEqual((save["number"], save["path"]), (3, path))
                if exists is None:
                    self.assertNotIn("file", save)
                    self.assertFalse(any("util.file_exists" in c for c in calls))
                if pending == ["pending"] * 5:
                    self.assertIsNone(event["save_s"])  # never seen ending: not done, as before
                done = dict(event, loaded=[16.0, "loaded"])
                self.assertEqual(judge.soak_load_done(done) and not done.get("problem"), problem is None and
                                 event["save_s"] is not None)

    def test_soak_reports_each_absent_process_from_the_sampler(self):
        import rig as rig_module
        from unittest.mock import Mock, patch
        for process, shell_name in (("matron", "norns"), ("scsynth", "scsynth"), ("sclang", "sclang")):
            with self.subTest(process=process):
                rig = Mock()
                rows = ["100.00 10.00"]
                for name, pid in (("norns", "11"), ("scsynth", "22"), ("sclang", "33")):
                    rows.append(name + (" none 0 0" if name == shell_name else " %s 10 20" % pid))
                rig.device.ssh.return_value = "\n".join(rows + ["45000"])
                rig.device.lua_value.return_value = "128"
                rig.report.return_value = {"cpu": "1", "xruns": "0"}
                rig.sample.side_effect = lambda: rig_module.Rig.sample(rig)
                rig.quiet.return_value = ([], [])
                with patch("section3.make_signals"), patch("section3.saved_paths_before"), patch("section3.remove_new_saves"):
                    sections.soak(rig, 0, loads=0, set_key=None)
                summary = rig.save_json.call_args.args[2]
                self.assertEqual(summary["pids"][process], ["none"])
                self.assertEqual(summary["verdict"], judge.FAILED)
                for check in (judge.soak, judge.soak_crash):
                    verdict, what = check(dict(summary, listens=self.soak_summary()["listens"]))
                    self.assertEqual(verdict, judge.FAILED, what)
                    self.assertIn(process + " absent", what)
                    self.assertNotIn("one pid each", what)

    def test_soak_pid_evidence_distinguishes_unread_absent_and_restarted(self):
        for check in (judge.soak, judge.soak_crash):
            for readings, status, reason in (
                    ([], judge.NOT_YET, "not read"), ([None], judge.NOT_YET, "not read"),
                    (["unknown"], judge.NOT_YET, "not read"), (["2", "unknown"], judge.NOT_YET, "not read"),
                    (["2", 2], judge.PASSED, "one pid each"),
                    (["2", "none"], judge.FAILED, "sclang absent"),
                    ([2, "3"], judge.FAILED, "sclang restarted")):
                with self.subTest(check=check.__name__, readings=readings):
                    summary = self.soak_summary()
                    summary["pids"]["sclang"] = readings
                    verdict, what = check(summary)
                    self.assertEqual(verdict, status, what)
                    self.assertIn(reason, what)
                    if "none" in readings:
                        self.assertNotIn("restarted", what)
            summary = self.soak_summary()
            summary["pids"] = {"matron": [], "scsynth": ["none"], "sclang": ["1", "2"]}
            verdict, what = check(summary)
            self.assertEqual(verdict, judge.FAILED, what)
            self.assertIn("scsynth absent", what)
            self.assertIn("sclang restarted", what)

    def test_an_unread_pid_map_preserves_an_independent_console_fault(self):
        for check in (judge.soak, judge.soak_crash):
            for pids in (["unread"], "unread"):
                summary = dict(self.soak_summary(), pids=pids)
                with self.subTest(check=check.__name__, pids=pids):
                    self.assertEqual(check(summary)[0], judge.NOT_YET)
                    summary["faults"] = [["sclang.txt", "sclang error", "ERROR: receiver is nil"]]
                    verdict, what = check(summary)
                    self.assertEqual(verdict, judge.FAILED, what)
                    self.assertIn("ERROR: receiver is nil", what)

    def test_6_1_passes_only_with_no_crash_no_silence_and_no_xrun_of_strata_s_own(self):
        self.assertEqual(judge.soak(self.soak_summary())[0], "PASSED")
        crashed = dict(self.soak_summary(), pids={"sclang": ["1", "9"], "scsynth": ["2"], "matron": ["3"]})
        self.assertEqual(judge.soak(crashed)[0], "FAILED")
        xruns = dict(self.soak_summary(), xruns={"strata": 3, "rig": 4})
        self.assertEqual(judge.soak(xruns)[0], "FAILED")
        silent = dict(self.soak_summary(), listens=[{"silent": [True, False], "clicks": [0, 0], "dropouts": [0, 0],
                                                     "zero_runs": [0, 0]}])
        self.assertEqual(judge.soak(silent)[0], "FAILED")

    def test_6_1_needs_the_half_hour_and_two_completed_long_loads_and_saves(self):
        # #1798: sections.soak writes each long load and save as an event; a failed one as {"problem": ...}
        whole = self.soak_summary()
        self.assertEqual(judge.soak(whole)[0], judge.PASSED)
        self.assertEqual(judge.soak(dict(whole, minutes=30))[0], judge.PASSED)
        done = whole["events"][0]
        for change, reason in (
                ({"minutes": 2}, "2 min soak"), ({"minutes": None}, "length not recorded"),
                ({"minutes": "30"}, "length not recorded"),
                ({"events": [{"t": 300, "problem": "buffer 8 did not load"}] * 3}, "buffer 8 did not load"),
                ({"events": [done, done, {"t": 900, "problem": "timed out"}]}, "timed out"),
                ({"events": []}, "0 long loads and saves completed"),
                ({"events": [done, dict(done, save_s=None)]}, "1 long loads and saves completed"),
                ({"events": [done, dict(done, loaded=None)]}, "1 long loads and saves completed"),
                ({"events": [done, dict(done, loaded=[0.0, "loaded"])]}, "1 long loads and saves completed"),
                # #2050: a save Strata refused (never pending, its time near 0), one the engine failed (no file),
                # and one whose outcome was never read (a soak saved before the outcome was kept) never count
                ({"events": [done, dict(done, save={"sent": False, "why": "loading"}, save_s=0.05)]},
                 "1 long loads and saves completed"),
                ({"events": [done, dict(done, save=dict(done["save"], file=False))]}, "1 long loads and saves completed"),
                ({"events": [done, {k: v for k, v in done.items() if k != "save"}]}, "1 long loads and saves completed"),
                ({"events": [done, dict(done, save=dict(done["save"], number=None))]},
                 "1 long loads and saves completed")):
            with self.subTest(change=change):
                summary = dict(whole, **change)
                if change.get("minutes", 0) is None:
                    summary.pop("minutes")
                verdict, what = judge.soak(summary)
                self.assertEqual(verdict, judge.NOT_YET, what)
                self.assertIn(reason, what)
                self.assertNotIn("sclang never crashes, held", what)
                # a measured fault still fails whatever the soak's length or loads
                crashed = dict(summary, pids=dict(whole["pids"], sclang=["1", "9"]))
                self.assertEqual(judge.soak(crashed)[0], judge.FAILED)
        self.assertEqual(judge.soak(dict(whole, events=[dict(done, loaded=True)] * 2))[0], judge.PASSED)

    def test_6_1_with_no_xrun_read_is_not_yet_never_zero_xruns(self):
        # #1799: no xrun count read (no field, one side only, or fewer than two reads) is a check not made
        whole = self.soak_summary()
        for xruns in (None, {}, {"strata": 0}, {"strata": 0, "rig": 0}, {"strata": 0, "rig": 0, "reads": 1},
                      {"strata": 0, "rig": None, "reads": 9}, {"strata": 0.0, "rig": 0, "reads": 9},
                      {"strata": 0, "rig": 0, "reads": "9"}, "0"):
            with self.subTest(xruns=xruns):
                summary = dict(whole, xruns=xruns)
                if xruns is None:
                    summary.pop("xruns")
                verdict, what = judge.soak(summary)
                self.assertEqual(verdict, judge.NOT_YET, what)
                self.assertIn("xruns not read", what)
                self.assertNotIn("xruns 0 of Strata", what)
                self.assertEqual(judge.soak_crash(summary)[0], judge.PASSED)  # #1388's, told there
                self.assertNotIn("0 xruns of Strata", judge.soak_crash(summary)[1])
        self.assertEqual(judge.soak(dict(whole, xruns={"strata": 0, "rig": 0, "reads": 2, "failed_reads": 0}))[0], judge.PASSED)
        # a measured xrun of Strata's own still fails, whatever else of the count is unread
        verdict, what = judge.soak(dict(whole, xruns={"strata": 3}))
        self.assertEqual(verdict, judge.FAILED, what)
        self.assertIn("#1388", what)

    def test_the_live_soak_and_its_rejudge_agree_on_a_soak_with_no_xrun_read(self):
        # #1799: every in-band read failed (Rig.sample's audio_error); the live summary is built as
        # sections.soak builds it, and the rejudge reads the same files
        import hashlib
        from rig import Rig
        for failed in (True, False):
            samples = [dict({"t": 1000.0 + 10 * i, "matron_pid": "3", "sclang_pid": "1", "scsynth_pid": "2"},
                            **({"audio_error": "rig.audio() timed out"} if failed else {"xruns": 0}))
                       for i in range(180)]
            good = [s for s in samples if "error" not in s]
            summary = dict(self.soak_summary(), recordings=[], recordings_kind="start-stop",
                           xruns=consoles.attribute_xruns(good, []))
            live, _ = judge.soak(summary)
            with self.subTest(failed=failed), tempfile.TemporaryDirectory() as folder:
                r = Rig("offline.invalid", folder)
                text = json.dumps(samples)
                r.write_evidence("6", "soak-samples.json", text)
                r.save_json("6", "soak", dict(summary, samples_sha256=hashlib.sha256(text.encode()).hexdigest()))
                sections.rejudge_soak(r)
                replayed = r.read_json("verdicts.json", {})["6.1"]["verdict"]
                self.assertEqual(live, judge.NOT_YET if failed else judge.PASSED)
                self.assertEqual(replayed, live)

    def test_a_soak_whose_in_band_reads_failed_has_its_xruns_unread_live_and_on_its_rejudge(self):
        # #2032: each failed read lost the count since the read before it (the counter clears on a read), so two
        # good reads among 180 are no measure of the soak; a measured xrun still fails
        import hashlib
        from rig import Rig
        def soak(failed, xruns_at=None):
            samples = [{"t": 1000.0, "xruns_before_soak": 3, "matron_pid": "3", "sclang_pid": "1", "scsynth_pid": "2"}]
            for index in range(1, 181):
                sample = {"t": 1000.0 + 10 * index, "matron_pid": "3", "sclang_pid": "1", "scsynth_pid": "2"}
                if index in failed:
                    sample["audio_error"] = "no `rig: audio` line for rig.audio(): ''"
                else:
                    sample["xruns"] = 2 if index == xruns_at else 0
                samples.append(sample)
            return samples
        for name, failed, xruns_at, expected in (
                ("the probe's: 178 of 180 failed", set(range(2, 180)), None, judge.NOT_YET),
                ("one failed", {90}, None, judge.NOT_YET),
                ("the last failed", {180}, None, judge.NOT_YET),
                ("every read answered", set(), None, judge.PASSED),
                ("a measured xrun beside failed reads", set(range(2, 100)), 150, judge.FAILED),
                # round 1: the soak's head failed, its xruns after (#2032), and the first interval's xruns (#2051)
                ("reads 1 to 90 failed", set(range(1, 91)), None, judge.NOT_YET),
                ("the first read failed, the next with xruns", {1}, 2, judge.FAILED),
                ("xruns in the first interval alone", set(), 1, judge.FAILED)):
            samples = soak(failed, xruns_at)
            good = [s for s in samples if "error" not in s]
            summary = dict(self.soak_summary(), recordings=[], recordings_kind="start-stop",
                           xruns=consoles.attribute_xruns(good, []))
            live, what = judge.soak(summary)
            with self.subTest(name), tempfile.TemporaryDirectory() as folder:
                self.assertEqual(live, expected, what)
                if expected == judge.NOT_YET:
                    self.assertIn("%d in-band xrun reads failed" % len(failed), what)
                    self.assertNotIn("xruns 0 of Strata", what)
                r = Rig("offline.invalid", folder)
                text = json.dumps(samples)
                r.write_evidence("6", "soak-samples.json", text)
                r.save_json("6", "soak", dict(summary, samples_sha256=hashlib.sha256(text.encode()).hexdigest()))
                sections.rejudge_soak(r)
                row = r.read_json("verdicts.json", {})["6.1"]
                self.assertEqual(row["verdict"], live, row["what"])
        # a summary that does not record its failed reads does not show the reads covered the soak
        verdict, what = judge.soak(dict(self.soak_summary(), xruns={"strata": 0, "rig": 0, "reads": 190}))
        self.assertEqual(verdict, judge.NOT_YET, what)
        self.assertIn("failed in-band xrun reads not recorded", what)

    def test_the_soak_after_a_reload_needs_its_half_hour(self):
        # #1798's second part: #1387's soak half judged at any length
        summary = {"console_coverage": observed_consoles(), "faults": [], "events": [],
                   "pids": {name: ["101"] for name in judge.SOAK_PROCESSES}}
        self.assertEqual(judge.soak_crash(dict(summary, minutes=30))[0], judge.PASSED)
        for minutes in (1, 0, None, "30"):
            with self.subTest(minutes=minutes):
                verdict, what = judge.soak_crash(dict(summary, minutes=minutes))
                self.assertEqual(verdict, judge.NOT_YET, what)
                self.assertIn("min needed" if minutes in (0, 1) else "length not recorded", what)
                failed = dict(summary, minutes=minutes, faults=[["sclang.txt", "sclang error", "ERROR: x"]])
                self.assertEqual(judge.soak_crash(failed)[0], judge.FAILED)
        verdict, what = judge.soak_crash(summary)
        self.assertEqual(verdict, judge.NOT_YET, what)
        self.assertIn("length not recorded", what)


class EmptyEvidence(unittest.TestCase):
    """Every judge given no evidence of its check (an empty list, a missing
    count) reads NOT YET or fails, never PASSED or PROXY, and never raises:
    an empty list passing an `all(...)` or a loop that checks nothing, or a
    max, min or index of an empty list."""

    def not_passed(self, result):
        verdict, what = result
        self.assertNotIn(verdict, (judge.PASSED, judge.PROXY), what)
        return verdict, what

    def test_17_4_with_no_set_measured_on_either_tier_is_not_yet(self):
        verdicts = judge.each_set({"Pi 4": {}, "CM3 proxy": {}})
        self.assertEqual(verdicts["17.4"][0], judge.NOT_YET, verdicts["17.4"][1])
        self.assertIn("not measured", verdicts["17.4"][1])

    def test_17_4_with_a_set_missing_on_a_tier_is_not_yet(self):
        def entry(key):
            return {"console_coverage": observed_consoles(2 if key == "cuts" else 1),
                    "ends_on": {"scene": "1", "name": key + " one"}, "first_scene_name": key + " one",
                    "patterns_on": "true", "install": {"second_copied_nothing": True}, "freeze_modes_hold": True,
                    "tier": "standard", "cpu_limited": True, "refused": [],
                    "console": ["scenes loaded from /x/factory/%s/set.scenes.data" % key],
                    "scenes": [1], "still": {"1": {"capture":[{"scene":"1", "patterns":"false"}]*2, "silent": False, "rms_db": [-20, -20], "peak_db": [-10, -10]}},
                    "steps": {"1": {"rms_db": [-20, -20], "peak_db": [-10, -10], "clicks": [0, 0]}}}
        whole = {key: entry(key) for key in judge.EACH_SET_KEYS}
        self.assertEqual(judge.each_set({"Pi 4": whole, "CM3 proxy": whole})["17.4"][0], judge.PROXY)
        short = {key: entry(key) for key in judge.EACH_SET_KEYS[:-1]}
        verdict, what = judge.each_set({"Pi 4": whole, "CM3 proxy": short})["17.4"]
        self.assertEqual(verdict, judge.NOT_YET, what)
        self.assertIn(judge.EACH_SET_KEYS[-1], what)
        # a reading with no channels does not crash the figures
        hollow = dict(whole, tide=dict(entry("tide"), still={"1": {"rms_db": [], "peak_db": []}}))
        judge.each_set({"Pi 4": hollow, "CM3 proxy": whole})

    def test_6_1_without_the_processes_pids_is_not_a_pass(self):
        summary = {"console_coverage": observed_consoles(), "minutes": 30, "listens": [{"silent": [False, False]}], "faults": [], "xruns": {"strata": 0, "rig": 0, "reads": 180, "failed_reads": 0},
                   "events": Judges().soak_summary()["events"]}
        self.not_passed(judge.soak(dict(summary, pids={})))
        self.not_passed(judge.soak(dict(summary, pids={"matron": [], "sclang": ["2"], "scsynth": ["3"]})))
        self.assertEqual(judge.soak(dict(summary, pids={"matron": ["1"], "sclang": ["2"], "scsynth": ["3"]}))[0],
                         judge.PASSED)

    def test_the_soak_after_a_reload_without_pids_is_not_a_pass(self):
        self.not_passed(judge.soak_crash({"minutes": 30, "pids": {}, "faults": []}))
        self.assertEqual(judge.soak_crash({"console_coverage": observed_consoles(), "minutes": 30, "faults": [],
                                           "pids": {"matron": ["1"], "sclang": ["2"], "scsynth": ["3"]}})[0],
                         judge.PASSED)

    def test_1350_with_no_reading_is_not_yet(self):
        self.assertEqual(judge.karplus_level({"pitches_hz": [], "readings": {}})[0], judge.NOT_YET)
        reading = {"loudest": {"rms_db": -20.0}, "peak_db": -10.0}
        part = {"pitches_hz": [110], "readings": {"karplus": {"110": reading}, "wave": {"110": reading}}}
        verdict, what = judge.karplus_level(part)  # fm never read at 110 Hz
        self.assertEqual(verdict, judge.NOT_YET, what)
        self.assertIn("fm at 110 Hz", what)

    def test_1392_with_no_type_measured_is_not_yet(self):
        out = {"tier": "standard", "cpu_limited": True, "seconds": 15.0, "single": {}, "seven": {}}
        self.assertEqual(judge.type_costs(out)[0], judge.NOT_YET)
        out = dict(out, single={"wave": 3}, seven={"key": "wave", "xruns": 9})
        self.assertEqual(judge.type_costs(out)[0], judge.PROXY)

    def test_the_cm3_proxy_s_load_with_its_xruns_unread_is_not_a_pass(self):
        out = Technique6().proxy_out()
        del out["xruns"]
        verdict, what = self.not_passed(judge.cm3_load(out, "7.2"))
        self.assertEqual(verdict, judge.NOT_YET, what)
        self.assertEqual(judge.cm3_load(dict(out, xruns=0), "7.2")[0], judge.PROXY)

    def test_4_4_with_nothing_measured_is_not_yet_never_a_crash(self):
        verdict, what = judge.filter_sends({})
        self.assertEqual(verdict, judge.NOT_YET, what)
        self.assertIn("the filters", what)

    def test_a_soak_with_no_listen_is_not_yet_and_a_fault_still_fails(self):
        summary = {"minutes": 30, "pids": {name: [1] for name in judge.SOAK_PROCESSES}, "faults": [], "listens": [],
                   "xruns": {"strata": 0, "rig": 0}}
        verdict, what = judge.soak(summary)
        self.assertEqual(verdict, judge.NOT_YET, what)
        self.assertIn("no listen", what)
        restarted = dict(summary, pids=dict(summary["pids"], sclang=[1, 2]))
        self.assertEqual(judge.soak(restarted)[0], judge.FAILED)

    def test_1389_with_nothing_read_is_not_yet(self):
        verdict, what = judge.restore_after_sets({})
        self.assertEqual(verdict, judge.NOT_YET, what)
        # #2146: a restore that refused the folder fails; one that stopped before it judged the folder is NOT YET
        self.assertEqual(judge.restore_after_sets({"status": 1, "text": "dust/data/strata holds more than a first run "
                                                   "writes, so nothing was removed"})[0], judge.FAILED)
        self.assertEqual(judge.restore_after_sets({"status": 1, "text": "device.sh: could not list dust/data/strata; "
                                                   "nothing was touched"})[0], judge.NOT_YET)

    def test_1384_s_resume_line_is_norns_own_only(self):
        own = "lua: /home/we/norns/lua/core/clock.lua:62: bad argument #1 to 'resume' (thread expected)"
        script = "lua: /home/we/dust/code/strata/lib/core/clock.lua:62: bad argument #1 to 'resume' (thread expected)"
        self.assertTrue(judge.RESUME_LINE.search(own))
        self.assertTrue(judge.RESUME_LINE.search("core/clock.lua:62: bad argument #1 to 'resume' (x)"))
        self.assertFalse(judge.RESUME_LINE.search(script))
        verdict, what = judge.reload_errors([("lua error", script)], 50)
        self.assertEqual(verdict, judge.FAILED, what)
        filed, unfiled = judge.filed_faults([("m", "lua error", script)])
        self.assertNotIn("#1384", filed)
        self.assertFalse(judge.RESUME_TRACE.match("\t/home/we/dust/code/strata/lib/core/clock.lua:62: in function "
                                                  "'core/clock.resume'"))

    def test_the_cm3_proxy_s_load_with_a_field_unread_is_not_yet_and_a_fault_it_reads_fails(self):
        out = {"tier": "standard", "cpu_limited": True, "jack_cpu_max": 50.0, "window_s": 20, "xruns": 0,
               "listen": {"silent": [False, False]}, "probe": {"engine": True, "missing": []}, "faults": []}
        self.assertEqual(judge.cm3_load({}, "7.2")[0], judge.NOT_YET)
        for field in ("tier", "cpu_limited", "jack_cpu_max", "listen", "probe"):
            verdict, what = judge.cm3_load({k: v for k, v in out.items() if k != field}, "7.2")
            self.assertEqual(verdict, judge.NOT_YET, (field, what))
            self.assertIn("rerun the step", what)
        for change in ({"tier": "high"}, {"cpu_limited": False}, {"jack_cpu_max": 91.0},
                       {"listen": {"silent": [True]}}, {"probe": {"engine": False, "missing": []}}):
            self.assertEqual(judge.cm3_load(dict(out, **change), "7.2")[0], judge.FAILED, change)

    def test_the_reloads_with_no_reload_are_not_yet(self):
        out = {"reloads": [], "times": [], "count": 0}
        self.assertEqual(judge.reloads(out)[0], judge.NOT_YET)
        self.assertEqual(judge.reloads({"reloads": [], "times": []})[0], judge.NOT_YET)
        self.assertEqual(judge.reproduced_1386(out, 3, 50)[0], judge.NOT_YET)
        self.assertEqual(judge.reload_errors([], 0)[0], judge.NOT_YET)

    def test_1385_with_no_trial_is_not_yet_and_an_empty_trial_does_not_crash(self):
        self.assertEqual(judge.backups_gave_way([])[0], judge.NOT_YET)
        self.not_passed(judge.backups_gave_way([{"before": {}, "after": {}, "loaded": True, "flashes": ["x"]}]))

    def test_1389_without_the_checksums_before_is_not_yet(self):
        out = {"status": 0, "kept_left": [], "sums_before": {}, "sums_restored": {}, "sets": ["cuts"]}
        self.assertEqual(judge.restore_after_sets(out)[0], judge.NOT_YET)

    def test_the_pixel_check_with_no_state_is_not_yet(self):
        self.assertEqual(judge.pixel_exact({})[0], judge.NOT_YET)
        self.assertEqual(judge.pixel_exact({}, issue="#1377", checks={"type_name_gap": True,
                                                                       "stub_calls_equal": True})[0], judge.NOT_YET)

    def test_4_4_with_no_send_tried_is_not_a_pass(self):
        filters = {"lowpass": {"low": 0, "mid": -10, "high": -40}, "highpass": {"low": -40, "mid": -10, "high": 0},
                   "bandpass": {"low": -30, "mid": 0, "high": -30}, "off": {"low": 0, "mid": 0, "high": 0}}
        out = {"filters": filters, "sends": {}, "fdn": {"tier": "standard"},
               "bypass": {"toggles": 4, "clicks": 0, "control_clicks": 0, "acted": True}}
        verdict, what = self.not_passed(judge.filter_sends(out))
        self.assertIn("no send", what)

    def test_the_load_steps_table_with_no_trial_does_not_crash(self):
        table = judge.load_steps({"16 s, full speed": {"trials": []}})
        self.assertEqual(table["cells"], {})


class ProofPlaces(unittest.TestCase):
    """The proof checks where it found what it injected: a pair of clicks
    1.000 s apart (sample-timed in the server), and a gap 1.000 s after a
    marking click, so a click or gap of the music's own does not count."""

    def test_the_injected_pair_is_two_clicks_a_second_apart(self):
        self.assertEqual(sections.pair_found([(1.402, 0.5), (2.402, 0.5)]), (1.402, 2.402))
        self.assertIsNone(sections.pair_found([(1.402, 0.5), (2.6, 0.5)]))
        self.assertIsNone(sections.pair_found([(1.402, 0.5)]))
        self.assertIsNone(sections.pair_found([(1.402, 0.5), (2.402, 0.5), (3.1, 0.2)]))  # a third: the music's

    def test_the_injected_gap_starts_a_second_after_its_mark(self):
        clicks = [(0.8, 0.1), (1.30, 0.5)]
        self.assertEqual(sections.gap_after_mark(clicks, [(2.301, 0.03)]), (1.30, 2.301))
        self.assertIsNone(sections.gap_after_mark(clicks, [(2.9, 0.03)]))
        self.assertIsNone(sections.gap_after_mark([], [(2.301, 0.03)]))


class LinkPeerTest(unittest.TestCase):
    def test_snapshot_requires_linkhuts_actual_state_fields(self):
        self.assertEqual(link_peer.snapshot("yes     | 1         | 4       | yes [playing]   | 90.00   | 31.25   | XXXX   "),
                         dict(enabled=True, peers=1, quantum=4, sync=True, playing=True, bpm=90., beat=31.25))
        self.assertIsNone(link_peer.snapshot("enabled | num peers | quantum | start stop sync | tempo | beats | metro"))
        self.assertIsNone(link_peer.snapshot("yes | 1 | 4 | yes [playing] | nan | nan | XXXX"))

    def test_reference_rejects_missing_edge_beats_but_admits_a_partial_initial_tone(self):
        rate, bpm = 12000, 120
        period = rate // 2
        audio = array("h", [0]) * (10 * period)
        # A cropped window begins and ends halfway through a beat.
        for beat in range(10):
            start = beat * period + period // 2
            hz = 1568 if not beat % 4 else 1109
            for k in range(rate // 10):
                audio[start + k] = int(16000 * math.sin(2 * math.pi * hz * k / rate))
        for edge in (0, 9):
            altered = audio[:]
            start = edge * period + period // 2
            altered[start:start+rate//10] = array("h", [0]) * (rate//10)
            with self.assertRaises(ValueError):
                link_peer.reference(altered, rate, bpm, 4)
        cropped = audio[period//2 + rate//25:]
        self.assertGreater(len(link_peer.reference(cropped, rate, bpm, 4)["accents"]), 1)
        first_full = period - rate//25
        cropped[first_full:first_full + rate//10] = array("h", [0]) * (rate//10)
        with self.assertRaises(ValueError):
            link_peer.reference(cropped, rate, bpm, 4)

    def test_peer_monitor_requires_timely_first_last_and_intermediate_readings(self):
        from unittest.mock import patch
        import threading
        peer = link_peer.Peer.__new__(link_peer.Peer)
        peer.condition, peer.monitors, peer.seq, peer.ended = threading.Condition(), [], 0, False
        def capture(readings):
            with patch.object(link_peer.time, "monotonic", side_effect=[0, *readings, 1]):
                with peer.monitor(peers=1) as stats:
                    for _ in readings:
                        peer.observe({"peers": 1})
                return stats
        self.assertEqual(capture([.1,.3,.5,.7,.9])["samples"], 5)
        for readings in ([.6], [.1,.3], [.7,.9], [.1,.9]):
            with self.assertRaises(RuntimeError):
                capture(readings)

    def test_bad_reference_keeps_the_preceding_endpoint_and_captured_wav_hash(self):
        from contextlib import contextmanager
        from pathlib import Path
        from unittest.mock import patch
        class Endpoint:
            @contextmanager
            def monitor(self, **expected):
                yield {"samples": 100}
            def wait(self, **expected):
                return dict(expected, beat=55)
        events = []
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder, "failed.wav")
            path.write_bytes(b"preserved raw audio")
            trial = dict(bpm=120, before={"beat": 44})
            with patch.object(link_peer, "capture", return_value=(48000, [[0] * 48000])):
                with self.assertRaises(ValueError):
                    link_peer.measure_output(path, ["out"], 1, [Endpoint()], trial,
                                             lambda event: events.append((event, dict(trial))))
            self.assertEqual(trial["before"], {"beat": 44})
            self.assertEqual(trial["after"][0]["beat"], 55)
            self.assertEqual(trial["frames"], 48000)
            self.assertEqual(len(trial["sha256"]), 64)
            self.assertEqual(trial["monitored"][0]["samples"], 100)
            self.assertEqual([event for event, _ in events], ["start", "wav", "endpoints", "error"])
            self.assertIn("error", events[-1][1])

    def test_short_jack_recording_cannot_qualify_a_full_minute(self):
        from unittest.mock import patch
        with patch.object(link_peer.subprocess, "run"), patch.object(
                link_peer.wavmeasure, "read_wav", return_value=(48000, [[0.] * 48000])):
            with self.assertRaisesRegex(ValueError, "duration"):
                link_peer.capture("unused", ["LinkHut:out_1"], 60)

    def test_identical_quarters_with_opposing_downbeats_cannot_prove_bar_alignment(self):
        a = dict(click_frames=list(range(6000, 966000, 24000)), accents=[2, 6, 10, 14, 18, 22, 26, 30, 34, 38])
        b = dict(click_frames=a["click_frames"], accents=[3, 7, 11, 15, 19, 23, 27, 31, 35, 39])
        self.assertEqual(link_peer.bar_alignment([a,a], 48000, 960000, 120), 0)
        with self.assertRaisesRegex(ValueError, "bar"):
            link_peer.bar_alignment([a,b], 48000, 960000, 120)

    def test_reference_measures_bar_accents_and_rejects_muted_or_doubled_beats(self):
        rate = 12000
        audio = array("h", [0]) * (5 * rate)
        for beat in range(10):
            hz = 1568 if not beat % 4 else 1109
            for k in range(rate // 12):
                audio[beat * rate // 2 + k] = int(16000 * math.sin(2 * math.pi * hz * k / rate))
        self.assertEqual(link_peer.reference(audio, rate, 120, 4)["accents"], [4, 8])
        for wrong in (3, 5):
            with self.assertRaises(ValueError):
                link_peer.reference(audio, rate, 120, wrong)
        for channel in (array("h", [0]) * len(audio), audio[::2]):
            with self.assertRaises(ValueError):
                link_peer.reference(channel, rate, 120, 4)

    def test_metronome_proof_checks_both_audio_channels_independently(self):
        rate = 48000
        left = array("h", [0]) * (3 * rate)
        for frame in range(12000, len(left), rate // 2):
            left[frame:frame + 10] = array("h", [10000] * 10)
        result = link_peer.compare_clicks([left, left], rate, 120, 4)
        self.assertEqual(result["pairs"], 6)
        for right in (array("h", [0]) * len(left), left[900:] + left[:900]):
            with self.assertRaises(ValueError):
                link_peer.compare_clicks([left, right], rate, 120, 4)
        missing = left[:]
        missing[36000:36010] = array("h", [0]) * 10
        with self.assertRaises(ValueError):
            link_peer.compare_clicks([missing, missing], rate, 120, 4)

class DeviceLinkTest(unittest.TestCase):
    def test_link_clock_requires_the_measured_source_quantum_tempo_and_one_peer(self):
        from link_clock import matched
        good = dict(source="link", peers=1, bpm=91.9999, quantum=4, beat=125.1)
        self.assertTrue(matched(good, 92))
        for key, bad in (("source", "internal"), ("peers", 0), ("peers", 2), ("bpm", 90),
                         ("bpm", float("nan")), ("quantum", 3), ("beat", float("inf"))):
            self.assertFalse(matched(dict(good, **{key: bad}), 92))

    def test_shifted_clock_marker_and_real_offset_have_distinct_outcomes(self):
        from section8_timing import offset_result as offsets
        self.assertEqual(offsets({"wrong": 3004, "beat": 4, "bar": -7}, 64), "aligned")
        self.assertEqual(offsets({"wrong": 3090, "beat": 90, "bar": 0}, 64), "outside one block")
        self.assertEqual(offsets({"wrong": 0, "beat": 0, "bar": 0}, 64), "displaced control unresolved")


class RecordingTiming(unittest.TestCase):
    def timing(self):
        self.assertIn("record_timing", sections.STEPS)
        import section8_timing
        return section8_timing

    def test_beat_and_bar_click_pair_reads_start_offset_in_samples(self):
        timing = self.timing()
        rate = 48000
        for shift in (0, 1152, -768):
            samples = [0.0] * rate
            for seconds in timing.MARKERS:
                samples[round(rate * seconds) + shift] = 0.5
            self.assertEqual(timing.marker_offset(samples, rate), shift)
        samples[100] = 0.5
        self.assertIsNone(timing.marker_offset(samples, rate))
        self.assertIsNone(timing.marker_offset([0] * rate, rate))

    def test_the_triggering_attack_and_every_following_attack_are_compared_to_the_source(self):
        timing = self.timing()
        source = timing.drum_signal()
        captured = [value * 0.7 for value in source[timing.RATE // 2:]]
        clean = timing.drum_errors(source, captured, timing.RATE)
        self.assertEqual(len(clean), 4)
        self.assertLess(max(clean), 0.001)
        for index in range(4):
            broken = list(captured)
            at = round((timing.HITS[index] - 0.5) * timing.RATE)
            broken[at:at + timing.ATTACK] = [0] * timing.ATTACK
            errors = timing.drum_errors(source, broken, timing.RATE)
            self.assertAlmostEqual(errors[index], 1)
        self.assertIsNone(timing.drum_errors(source, captured[:timing.RATE // 4], timing.RATE))

    def test_rejudge_requires_the_evidence_wavs_and_their_run(self):
        timing = self.timing()
        import rig as rigmod
        with tempfile.TemporaryDirectory() as folder:
            r = rigmod.Rig("device.invalid", folder)
            for item in ("8.3", "8.5"):
                self.assertEqual(timing.assess(r, {"commit": "123", "model": "Pi", "passed": True}, item)[0],
                                 judge.NOT_YET)


    def test_rejudge_recomputes_threshold_and_displaced_marker_controls(self):
        import rig as rigmod
        timing = self.timing()
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline", folder)
            rig.write_json_atomic("expected.json", {"commit": "123"})
            data, _, _, wav = self.captured(rig, "8.5")
            source = timing.drum_signal(data["capture"])
            omitted = source[:]
            head = round(timing.HITS[0] * timing.RATE)
            omitted[head:head + timing.ATTACK] = [0] * timing.ATTACK
            cut = head - 220
            self.assertEqual(timing.assess(rig, data, "8.5")[0], judge.PASSED)
            wav("threshold", omitted[cut:])
            self.assertEqual(timing.assess(rig, data, "8.5")[0], judge.FAILED)
            wav("threshold", source)
            self.assertEqual(timing.assess(rig, data, "8.5")[0], judge.NOT_YET)
            wav("threshold", source[cut:])
            wav("erased", source[cut:])
            self.assertEqual(timing.assess(rig, data, "8.5")[0], judge.NOT_YET)

            data, _, _, wav = self.captured(rig, "8.3")
            def pair(name, shift):
                samples = [0.] * timing.RATE
                for marker in timing.MARKERS:
                    samples[round((marker + shift) * timing.RATE)] = .5
                wav(name, samples)
            self.assertIn("Link", timing.assess(rig, data, "8.3")[1])
            pair("bar", -.03)
            self.assertEqual(timing.assess(rig, data, "8.3")[0], judge.FAILED)
            pair("wrong", 0)
            self.assertEqual(timing.assess(rig, data, "8.3")[0], judge.NOT_YET)


    def captured(self, rig, item, model="Raspberry Pi 4 Model B"):
        """Independent saved files and ledger entries on an identified board."""
        import uuid
        timing = self.timing()
        run_id = uuid.uuid4().hex
        context = dict(capture=run_id, model=model, hardware=timing.hashlib.sha256(model.encode()).hexdigest(),
                       engine_broken=None)
        run = dict(context, commit="123", date="2026-12-03 12:00")
        meta = dict(run, kind=timing.ITEMS[item], trials={}, files={}, restored=True, block_frames=64)
        def save():
            rig.save_json("8", "record-%s-%s" % (meta["kind"], timing.board(model)), meta, run=run)
        def wav(name, data, right=None):
            path = rig.evidence_path("8/timing-" + run_id, name + ".wav", run=run)
            wm.write_wav(path, timing.RATE, [data, right if right is not None else data])
            meta["files"][name] = {"path": os.path.relpath(path, rig.out), "sha256": timing.digest(path)}
        if item == "8.3":
            for name, q, shift in (("wrong", 1, timing.DISPLACE), ("beat", 1, 0), ("bar", 4, 0)):
                duration = (q - .25) * .5
                meta["trials"][name] = dict(clock="internal", sync=2 if q == 1 else 3, target=q,
                    arm_beat=.25, beat_seconds=.5, arm_wall=10., target_beat=q, target_wall=10.+duration,
                    target_beat_seconds=.5, shift=shift, server_lead=.12, source=2, threshold=1)
                samples = [0.] * timing.RATE
                for mark in timing.MARKERS:
                    samples[round((mark+shift)*timing.RATE)] = .5
                wav(name, samples)
        else:
            source = timing.drum_signal(run_id)
            start = round(timing.HITS[0] * timing.RATE)
            cut = start - 220
            erased = source[:]
            erased[start:start+timing.ATTACK] = [0] * timing.ATTACK
            meta["trials"] = {"free": [1, 1, 1], "threshold": [1, 1, 8], "erased": [1, 1, 8]}
            meta["input_xruns"] = dict.fromkeys(meta["trials"], 0)
            for name, samples in (("source",source),("erased-source",erased),("free",source),("threshold",source[cut:]),("erased",erased[cut:])):
                wav(name, samples)
        save()
        return meta, run, save, wav

    def test_timing_checks_the_observed_boundary_even_when_both_arm_estimates_agree(self):
        import rig as rigmod
        timing = self.timing()
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline",folder)
            meta, _, _, _ = self.captured(rig,"8.3")
            meta["trials"]["bar"]["target_wall"] += .12
            actual = timing.assess(rig,meta,"8.3")
            self.assertEqual(actual[0], judge.NOT_YET)
            self.assertIn("phase", actual[1])

    def test_all_clock_fields_are_typed_and_finite(self):
        import rig as rigmod
        timing = self.timing()
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline",folder)
            meta, _, _, _ = self.captured(rig,"8.3")
            trial = meta["trials"]["bar"]
            for field in ("beat_seconds","arm_beat","arm_wall","target_beat","target_wall","target_beat_seconds",
                          "server_lead","target","shift","sync","threshold","source"):
                value = trial[field]
                for invalid in (True, float("inf"), float("nan"), "0", 10**400):
                    with self.subTest(field=field, invalid=invalid):
                        trial[field] = invalid
                        self.assertNotIn("internal aligned", timing.assess(rig,meta,"8.3")[1])
                trial[field] = value

    def test_a_playback_xrun_cannot_be_charged_to_the_input_recorder(self):
        import rig as rigmod
        timing = self.timing()
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline", folder)
            meta, _, _, _ = self.captured(rig, "8.5")
            for key in ("free", "threshold", "erased"):
                for value in (None,1):
                    meta["input_xruns"][key] = value
                    self.assertEqual(timing.assess(rig, meta, "8.5")[0], judge.NOT_YET)
                meta["input_xruns"][key] = 0

    def test_one_free_hit_cannot_excuse_damage_to_another_or_an_unresolved_channel(self):
        import rig as rigmod
        timing = self.timing()
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline",folder)
            meta, _, _, wav = self.captured(rig,"8.5")
            source = timing.drum_signal(meta["capture"])
            first, fourth = [round(timing.HITS[i]*timing.RATE) for i in (0,3)]
            cut = first - 220
            baseline, damaged = source[:], source[cut:]
            baseline[fourth:fourth+21] = [0.]*21
            damaged[220:240] = [0.]*20
            wav("free",baseline)
            wav("threshold",damaged)
            self.assertNotEqual(timing.assess(rig,meta,"8.5")[0],judge.PASSED)
            wav("free",source,[value/16000 for value in source])
            wav("threshold",source[cut:],[value/16000 for value in source[cut:]])
            self.assertNotEqual(timing.assess(rig,meta,"8.5")[0],judge.PASSED)

    def test_a_capture_cannot_count_as_two_boards_or_lose_a_broken_graph(self):
        import rig as rigmod
        import rejudge
        timing = self.timing()
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline",folder)
            a, run, save, wav = self.captured(rig,"8.5")
            def verdict():
                rejudge.rejudge(rigmod.Rig("offline",folder), only=["8.5"])
                return rig.read_json("verdicts.json",{})["8.5"]
            rig.save_json("8","record-drums-cm3",dict(a, model="Compute Module 3"),run=run)
            self.assertEqual(verdict()["verdict"],judge.NOT_YET)
            b, _, _, _ = self.captured(rig,"8.5","Compute Module 3")
            self.assertEqual(verdict()["verdict"],judge.PASSED)  # separate hardware and recorded capture codes
            b["engine_broken"] = ["missing mix stage","startup/probe.json"]
            broken = dict(rig.read_json("runs.json",{})["8/record-drums-cm3.json"],engine_broken=b["engine_broken"])
            for record in b["files"].values():
                ledger = rig.read_json("runs.json",{})
                ledger[record["path"]].update(engine_broken=b["engine_broken"])
                rig.write_json_atomic("runs.json",ledger)
            rig.save_json("8","record-drums-cm3",b,run=broken)
            v = verdict()
            self.assertEqual(v["verdict"],judge.FAILED)
            self.assertIn("missing mix stage",v["what"])

    def test_a_late_engine_probe_survives_rejudge_only_for_the_captures_it_examined(self):
        import rig as rigmod
        import rejudge
        timing = self.timing()
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline", folder)
            self.captured(rig, "8.5")
            def another_cm3(gain):
                meta, _, save, wav = self.captured(rig, "8.5", "Compute Module 3")
                signal = timing.drum_signal(meta["capture"])
                first = round(timing.HITS[0] * timing.RATE)
                cut = first - 220
                erased = signal[:]
                erased[first:first+timing.ATTACK] = [0.] * timing.ATTACK
                for name, wave in (("free",signal),("threshold",signal[cut:]),("erased",erased[cut:])):
                    wav(name,[x*gain for x in wave])
                save()
                return meta["capture"]
            capture = another_cm3(.8)
            timing.judgments(rig,"8.5")
            self.assertEqual(rig.read_json("verdicts.json",{})["8.5"]["verdict"], judge.PASSED)
            rig.engine_broken = ("missing mix stage","startup/probe.json")
            timing.judgments(rig,"8.5", probe_capture=capture)
            def fresh():
                rejudge.rejudge(rigmod.Rig("offline",folder), only=["8.5"])
                return rig.read_json("verdicts.json",{})["8.5"]
            self.assertEqual(fresh()["verdict"], judge.FAILED)
            self.assertIn("missing mix stage",fresh()["what"])
            another_cm3(.7)
            self.assertEqual(fresh()["verdict"], judge.PASSED)

    def test_canceling_the_clock_prevents_a_delayed_recording_and_restores_the_slot(self):
        import subprocess
        timing = self.timing()
        self.assertTrue(hasattr(timing,"SYNC_ARM") and hasattr(timing,"CANCEL_CLOCK"))
        code = '''calls=0; beats=0.25; clock={get_beats=function() return beats end,get_beat_sec=function() return .5 end,
        sync=function() coroutine.yield() end,run=function(f) task=coroutine.create(f); coroutine.resume(task); return 7 end,
        cancel=function(id) assert(id==7) end}; util={time=function() return 0 end}; params={set=function() end};
        function record_buffer() calls=calls+1 end; osc={send=function() end};
        ''' + timing.SYNC_ARM % (2,1,timing.MARKERS[0],0) + '\n' + timing.CANCEL_CLOCK + '''
        assert(coroutine.resume(task)); assert(calls==0)
        '''
        answer = subprocess.run(["lua","-"],input=code,text=True,capture_output=True,timeout=10)
        self.assertEqual(answer.returncode,0,answer.stderr)

    def test_weak_negative_input_does_not_raise_the_positive_error_bound(self):
        import rig as rigmod
        timing = self.timing()
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline", folder)
            data, _, _, wav = self.captured(rig, "8.5")
            def original(name):
                return wm.read_wav(os.path.join(folder, data["files"][name]["path"]))[1][0]
            erased = original("erased")
            wav("erased", [x / 100 for x in erased])
            actual = original("threshold")
            actual[220:220+timing.ATTACK] = [0.90*x for x in actual[220:220+timing.ATTACK]]
            wav("threshold", actual)
            self.assertEqual(timing.assess(rig, data, "8.5")[0], judge.NOT_YET)

    def test_a_quiet_threshold_take_must_capture_the_resolvable_leading_samples(self):
        import rig as rigmod
        timing = self.timing()
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline", folder)
            data, _, _, wav = self.captured(rig, "8.5")
            source = timing.drum_signal(data["capture"])
            onset = round(timing.HITS[0] * timing.RATE)
            quiet = [x * .0033 for x in source[onset-220:]]
            wav("threshold", quiet)
            self.assertEqual(timing.assess(rig, data, "8.5")[0], judge.PASSED)
            # Sample 12 is six PCM counts at this gain. A quiet channel with
            # fourteen missing leading samples still fitted the whole-hit RMS.
            self.assertGreater(quiet[232] * 32768, 6)
            for hit in (0, 3):
                start = 220 + round((timing.HITS[hit] - timing.HITS[0]) * timing.RATE)
                clipped = quiet[:]
                clipped[start:start+14] = [0.] * 14
                wav("threshold", quiet, clipped)
                self.assertEqual(timing.assess(rig, data, "8.5")[0], judge.NOT_YET, hit)

    def test_cancel_runs_as_matron_chunks_even_with_an_unrelated_global_task(self):
        import subprocess
        timing = self.timing()
        script = """t={id=88}; rig8_clock={id=7}; canceled={}
        clock={cancel=function(id) table.insert(canceled,id) end}
        """
        for line in timing.CANCEL_CLOCK.splitlines():
            script += "assert(load(" + json.dumps(line) + "))()\n"
        script += "assert(#canceled==1 and canceled[1]==7 and t.id==88 and rig8_clock==nil)"
        result = subprocess.run(["lua","-"],input=script,text=True,capture_output=True)
        self.assertEqual(result.returncode,0,result.stderr)

    def test_the_jack_client_startup_error_survives_an_empty_redirected_port_file(self):
        import subprocess
        from unittest.mock import patch
        from pathlib import Path
        timing = self.timing()
        class LocalDevice:
            def ssh(self, command):
                return subprocess.check_output(["sh","-c",command],text=True)
            def send(self, source, dest):
                Path(dest).write_text("raise RuntimeError('synthetic JACK startup failure')\n" if dest.endswith(".py") else "")
        with tempfile.TemporaryDirectory() as directory, patch.object(norns, "RIG_AUDIO", directory):
            rig = type("LocalRig",(),{"device": LocalDevice()})()
            with self.assertRaisesRegex(norns.RigError,"synthetic JACK startup failure"):
                with timing.start_input(rig, "unused"):
                    self.fail("broken client published a port")

    def test_a_board_replacement_does_not_release_the_other_capture_graph_fault(self):
        import rig as rigmod
        timing = self.timing()
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline",folder)
            self.captured(rig, "8.5")
            b, _, _, _ = self.captured(rig, "8.5", "Compute Module 3")
            rig.engine_broken = ("missing mix stage", "startup/probe.json")
            timing.judgments(rig, "8.5", probe_capture=b["capture"])
            self.captured(rig, "8.5")
            fresh = rigmod.Rig("offline",folder)
            timing.judgments(fresh, "8.5")
            v = fresh.read_json("verdicts.json",{})["8.5"]
            self.assertEqual(v["verdict"], judge.FAILED)
            self.assertIn("cm3", v["what"])
            self.assertIn("missing mix stage", v["what"])
            self.captured(rig, "8.5", "Compute Module 3")
            timing.judgments(fresh, "8.5")
            self.assertEqual(fresh.read_json("verdicts.json",{})["8.5"]["verdict"],judge.PASSED)

    def test_a_legacy_unattributed_graph_verdict_keeps_its_original_capture_set(self):
        import rig as rigmod
        timing = self.timing()
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline", folder)
            self.captured(rig, "8.5")
            self.captured(rig, "8.5", "Compute Module 3")
            timing.judgments(rig, "8.5")
            row = rig.read_json("verdicts.json", {})["8.5"]
            # The previous schema attached the late probe only to the aggregate.
            rig.engine_broken = ("missing mix stage", "startup/probe.json")
            rig.verdict("8.5", judge.PASSED, row["what"], evidence=row["evidence"])
            self.captured(rig, "8.5")
            fresh = rigmod.Rig("offline", folder)
            timing.judgments(fresh, "8.5")
            row = fresh.read_json("verdicts.json", {})["8.5"]
            self.assertEqual(row["verdict"], judge.FAILED)
            self.assertIn("affected capture unrecorded", row["what"])
            self.captured(rig, "8.5", "Compute Module 3")
            timing.judgments(fresh, "8.5")
            self.assertEqual(fresh.read_json("verdicts.json", {})["8.5"]["verdict"], judge.PASSED)

    def test_independent_runs_of_the_same_drums_pass_but_transplanting_a_take_does_not(self):
        import rig as rigmod
        timing = self.timing()
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline", folder)
            a, _, _, _ = self.captured(rig, "8.5")
            b, _, save, wav = self.captured(rig, "8.5", "Compute Module 3")
            def result():
                timing.judgments(rig, "8.5")
                return rig.read_json("verdicts.json", {})["8.5"]["verdict"]
            self.assertEqual(result(), judge.PASSED)
            for name in ("free", "threshold", "erased"):
                source = wm.read_wav(os.path.join(folder, a["files"][name]["path"]))[1][0]
                orig = wm.read_wav(os.path.join(folder, b["files"][name]["path"]))[1][0]
                wav(name, source)
                save()
                self.assertEqual(result(), judge.NOT_YET, name)
                wav(name, orig)
                save()

    def test_marker_uses_the_clock_that_actually_woke_at_the_bar(self):
        import subprocess
        timing = self.timing()
        chunk = timing.SYNC_ARM % (3, 4, timing.MARKERS[0], 0)
        # The observation at the bar moves 120 ms from the arm-time prediction.
        script = '''local b,w=0.25,10; local started,mark; params={set=function() end,string=function() return "internal" end,
        get=function() return 1 end}; function record_buffer() started=w end; util={time=function() return w end}
        clock={get_beats=function() return b end,get_beat_sec=function() return .5 end,sync=coroutine.yield,
        run=function(f) task=coroutine.create(f); assert(coroutine.resume(task));return 1 end};
        osc={send=function(_,_,args) mark=args[1] end}
        ''' + chunk + '''
        assert(coroutine.resume(task)); assert(started==10 and mark==nil)
        b,w=4,11.995; assert(coroutine.resume(task)); assert(math.abs(mark-(w+.125))<1e-8)
        '''
        run = subprocess.run(["lua","-"],input=script,text=True,capture_output=True,timeout=10)
        self.assertEqual(run.returncode,0,run.stderr)

    def test_drums_leave_out_of_range_softcut_samples_alone_even_on_interrupt(self):
        import inspect
        import ast
        timing = self.timing()
        # The entire device path must leave the unrelated float sample storage alone.
        # Catch the old lossy writer as well as future backup/restore mutations.
        source = inspect.getsource(timing)
        lua = "\n".join(n.value for n in ast.walk(ast.parse(source)) if isinstance(n,ast.Constant)
                        and isinstance(n.value,str))
        self.assertNotRegex(lua, r"softcut\.(buffer_|position|play|enable)")
        self.assertTrue(hasattr(timing,"start_input"))


class RecordingLoad(unittest.TestCase):
    def case(self, writers):
        import section8_load as load
        route = [1, 0, 0, 0, 0, 0, 0]
        rows = []
        for index, (voice, source) in enumerate([(0, 1)] + load.switch_plan()):
            route[voice] = source
            for sample in range(3):
                tick = 3 * index + sample
                rows.append({"t": tick / 20, "sources": list(route), "sizes": [0.5] * 7, "running": [1] * 7,
                             "heads": [tick % 128] * writers + [-1] * (8 - writers),
                             "tails": [0]*7, "loops": [1] * writers + [0] * (8 - writers), "levels": [0.1] * 7})
        channels = [{"silent": False, "dropouts_measurable": True, "dropouts": [], "zero_runs": []} for _ in range(2)]
        return {"requested_slots": list(range(1 if writers == 1 else 2, writers+1)), "rows": rows, "capture": {"seconds": 40, "channels": channels}, "bytes_before": 4096,
                "bytes_after": 1500000, "live_after": True, "done": True, "samples": [{"t": t} for t in (1, 2, 3)],
                "counts": {name: {"setGrainSource": len(load.switch_plan())} for name in ("lua_names", "sclang_names")},
                "cpu_during": [{"switch": k, "at": 130+k*0.15, "cpu": 50, "xruns": 0}
                               for k in range(len(load.switch_plan())+2)],
                "gap_s": 0.003, "matron_gap": {"wakes": "950", "max_ms": "15.3"}, "faults": [],
                "console_coverage": observed_consoles(), "console_marks": [True, True]}

    def run_data(self):
        return {"model": "Raspberry Pi 4 Model B", "tier": "high", "max_khz": [1500000]*4, "hardware_khz": [1500000]*4,
                "replacement_control": [{"source": 0, "tails": 0, "level": 0.1},
                                        {"source": 8, "tails": 1, "level": .05},
                                        {"source": 8, "tails": 0, "level": 0},
                                        {"source": 8, "tails": 0, "level": 0}],
                "stall_proof": {"stall_s": 0.5, "gap_s": 0.501}, "quiet_levels": [[0] * 7] * 3,
                "mute_levels": [[0 if i == v else 0.1 for i in range(7)] for v in range(7)],
                "cases": {str(n): self.case(n) for n in (0, 1, 8)}}

    def test_matron_whole_float_counts_and_invalid_counts_preserve_independent_cpu(self):
        import section8_load as load
        parse = load.parse_cpu_rows
        fmt = "1796331299.646 rig: audio at=1796331299.645 cpu=83.4 switch=1 xruns="
        for token, expected in (("0.0", 0), ("14.0", 14), ("7", 7), ("7.00", 7), ("1.4e1", 14), ("+14", 14), ("0e200", 0)):
            self.assertEqual(parse([fmt + token]), [{"switch": 1, "at": 1796331299.645, "cpu": 83.4, "xruns": expected}])
        for token in ("2.5", "14e-1", "-1.0", "NaN", "inf", "1e1000000000"):
            self.assertEqual(parse([fmt + token]), [{"switch": 1, "at": 1796331299.645, "cpu": 83.4}])
        self.assertEqual(parse(["rig: audio cpu=42.0 xruns=0.0", "console echo " + fmt + "0.0"]), [])

    def test_archive_rejudge_reads_the_recorded_case_console_without_changing_the_first_result(self):
        import rejudge
        import rig as rigmod
        import section8_load as load
        from pathlib import Path
        with tempfile.TemporaryDirectory() as folder:
            r = rigmod.Rig("offline", folder)
            out = self.run_data()
            name = "8/record-load-" + "a"*32
            out.update(folder=name, result_file=name + "/result.json")
            raw = Path(folder, name)
            raw.mkdir(parents=True)
            count = len(load.switch_plan())
            for n, case in out["cases"].items():
                capture = name + "/matron-12000" + n + ".txt"
                case.update(cpu_during=[], consoles=[capture, capture.replace("matron", "sclang")])
                start = 10000 * (1+int(n))
                case["samples"] = [{"t": start}, {"t": start+count+3}]
                lines = ["%.3f rig: audio at=%d cpu=%d switch=%d xruns=%d.0" %
                         (start+k+1, k+1, 99 if k in (0, count+1) else 42+int(n), k,
                          100 if k in (0, count+1) else int(n)) for k in range(count+2)]
                Path(folder, capture).write_text("\n".join(lines))
                for row in case["rows"]:
                    row["t"] *= 5
            r.save_json(name, "result", out)
            first = (raw/"result.json").read_bytes()
            run = next(entry[2] for entry in rejudge.ENTRIES if entry[0] == "8.1")
            verdict, detail = run(r, out)
            self.assertEqual(verdict, judge.NOT_YET, detail)
            self.assertIn("fast applied switches", detail)
            self.assertIn("50.0% peak JACK, 1824 xruns", detail)
            self.assertIn("42.0% peak JACK, 0 xruns", detail)
            self.assertFalse(out["cases"]["8"]["cpu_during"])
            self.assertEqual((raw/"result.json").read_bytes(), first)
            # Even with the immutable index untouched, a redirected console's
            # contents must match the independent soak clock for this phase.
            eight = Path(folder, out["cases"]["8"]["consoles"][0])
            eight.write_bytes(Path(folder, out["cases"]["0"]["consoles"][0]).read_bytes())
            mixed = run(r, out)[1]
            self.assertNotIn("8 writer(s), fast applied switches on the meter clock (observed", mixed)
            self.assertIn("42.0% peak JACK, 0 xruns", mixed)
            # A pointer swapped to the one-writer console cannot supply eight-writer data.
            out["cases"]["8"]["consoles"] = out["cases"]["1"]["consoles"]
            self.assertNotIn("50.0% peak JACK, 1824 xruns", run(r, out)[1])

    def test_recording_load_is_registered_and_a_clean_pi4_retains_the_cm3_obligation(self):
        self.assertIn("record_load", sections.STEPS)
        for item in ("8.1", "8.2"):
            verdict, text = judge.record_load(self.run_data(), item)
            self.assertEqual(verdict, "NOT YET")
            self.assertIn("Pi 4 measured", text)
            self.assertIn("CM3", text)

    def test_missing_topology_or_switches_cannot_clear_a_phase(self):
        self.assertTrue(hasattr(judge, "record_load"))
        for field, value in (("heads", [-1] * 8), ("loops", [0] * 8), ("sizes", [0.1] * 7),
                             ("running", [1] * 6 + [0]), ("sources", [0] * 7)):
            out = self.run_data()
            for row in out["cases"]["8"]["rows"]:
                row[field] = value
            self.assertIn("unverified", judge.record_load(out, "8.1")[1])
        out = self.run_data()
        out["cases"]["1"]["counts"]["sclang_names"]["setGrainSource"] -= 1
        self.assertIn("unverified", judge.record_load(out, "8.2")[1])

    def test_static_heads_slowly_applied_routes_and_absent_reactivity_are_inconclusive(self):
        for change in ("static head", "slow changes", "header only", "no matron reads", "wrong tap"):
            out = self.run_data()
            case = out["cases"]["8"]
            if change == "static head":
                for row in case["rows"]: row["heads"][2] = 999
            elif change == "slow changes":
                for row in case["rows"]: row["t"] *= 5
            elif change == "header only":
                case["bytes_before"] = 44
            elif change == "no matron reads":
                case["matron_gap"] = {}
            else:
                out["mute_levels"][2][2] = .1
            self.assertIn("unverified", judge.record_load(out, "8.1")[1], change)

    def test_measured_failure_with_one_writer_survives_missing_eight_writer_evidence(self):
        out = self.run_data()
        out["cases"]["1"]["cpu_during"][1]["cpu"] = 80
        del out["cases"]["8"]
        self.assertEqual(judge.record_load(out, "8.1")[0], "FAILED")

    def test_writer_stopping_partway_through_the_switches_is_unverified(self):
        out = self.run_data()
        for row in out["cases"]["8"]["rows"][2:]:
            row["heads"][7] = 1
        self.assertIn("unverified", judge.record_load(out, "8.1")[1])
        self.assertIn("head", judge.record_load(out, "8.1")[1])

    def test_cpu_requires_reads_inside_the_switch_loop(self):
        out = self.run_data()
        reads = out["cases"]["8"]["cpu_during"]
        out["cases"]["8"]["cpu_during"] = [reads[0], reads[-1]]
        self.assertIn("unverified", judge.record_load(out, "8.1")[1])

    def test_a_fading_source_and_one_faint_peak_do_not_credit_its_replacement(self):
        out = self.run_data()
        first_switch = None
        for k, row in enumerate(out["cases"]["8"]["rows"]):
            if row["sources"][1] != 0:
                if first_switch is None:
                    first_switch = row["t"]
                if row["t"] - first_switch < 2:
                    row["tails"][1] = 1
                else:
                    row["levels"][1] = 0.00032 if k % 3 == 1 else 0.0
        self.assertEqual(judge.record_load(out, "8.2")[0], "FAILED")
        out = self.run_data()
        for row in out["cases"]["8"]["rows"]:
            if row["sources"][1] != 0:
                row["tails"][1] = 1
        self.assertIn("unverified", judge.record_load(out, "8.2")[1])

    def test_missing_settled_silence_control_cannot_credit_taps(self):
        out = self.run_data()
        out["replacement_control"] = out["replacement_control"][:2]
        self.assertIn("unverified", judge.record_load(out, "8.2")[1])

    def test_allocation_failure_survives_a_missing_writer_and_silent_channel_survives_missing_cpu(self):
        out = self.run_data()
        eight = out["cases"]["8"]
        for row in eight["rows"]:
            row["heads"][7], row["loops"][7] = -1, 0
        eight["faults"] = [["sclang.txt", "alloc failed", "alloc failed"]]
        self.assertEqual(judge.record_load(out, "8.2")[0], "FAILED")
        out = self.run_data()
        eight = out["cases"]["8"]
        eight["capture"]["channels"][1].update(silent=True, dropouts_measurable=False)
        del eight["samples"]
        del out["cases"]["1"]
        self.assertEqual(judge.record_load(out, "8.1")[0], "FAILED")

    def test_final_restore_checks_live_data_and_scratch_after_lost_ack(self):
        import subprocess
        from pathlib import Path
        from unittest.mock import Mock, patch
        import rig as rigmod
        import section8_load as load

        for failure in ("lost reply", "timeout", "data still kept", "scratch replaced", "live scratch replaced", "absent", "foreign absent marker"):
            with self.subTest(failure=failure), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                data, scratch = root / "dust/data/strata", root / load.SCRATCH
                kept_data, kept_audio = data.with_name("strata-kept-fixture"), root / load.KEPT
                data.mkdir(parents=True)
                scratch.parent.mkdir(parents=True)
                (data / "session").write_text("player")
                scratch_id = None
                if failure not in ("absent", "foreign absent marker"):
                    scratch.mkdir()
                    (scratch / "buf1.wav").write_text("original")
                    scratch_id = scratch.stat().st_ino
                data_id = data.stat().st_ino
                r = rigmod.Rig("offline", str(root / "evidence"))
                r.load_script = Mock()
                r.verdict = Mock()

                def shell(command, check=True):
                    result = subprocess.run(["sh", "-ec", command], cwd=root, text=True, capture_output=True)
                    if check and result.returncode:
                        raise norns.RigError(result.stderr or command)
                    return result.stdout if check else (result.returncode, result.stdout)

                def device_sh(action, timeout):
                    if action == "set-aside":
                        data.rename(kept_data)
                        data.mkdir()
                        return 0, "set aside"
                    self.assertEqual(action, "restore")
                    if failure != "data still kept":
                        data.rmdir()
                        kept_data.rename(data)
                    if failure == "scratch replaced":
                        (kept_audio / "original").rename(kept_audio / "displaced")
                        (kept_audio / "original").mkdir()
                    if failure == "live scratch replaced":
                        scratch.rename(scratch.with_name("displaced-workload"))
                        scratch.mkdir()
                        (scratch / "buf1.wav").write_text("foreign")
                    if failure == "foreign absent marker":
                        (kept_audio / "absent").write_text("another-run")
                    if failure == "timeout":
                        raise subprocess.TimeoutExpired(action, timeout)
                    return 255, "lost restore acknowledgement"

                def workload(_rig, _out):
                    scratch.mkdir(exist_ok=True)
                    (scratch / "buf1.wav").write_text("workload")

                r.device.ssh, r.device_sh = shell, device_sh
                pending = failure in ("data still kept", "scratch replaced", "live scratch replaced", "foreign absent marker")
                with patch.object(load, "measure", side_effect=workload):
                    if pending:
                        with self.assertRaises(norns.RigError):
                            load.record_load(r)
                    else:
                        load.record_load(r)
                result = r.read_json("8/record-load.json", {})
                window = r.read_json("expected.json", {})["set_aside"]
                if pending:
                    self.assertEqual(window, kept_data.name)
                    self.assertEqual(r.load_script.call_count, 1)
                    self.assertEqual((scratch / "buf1.wav").read_text(), "foreign" if failure == "live scratch replaced" else "workload")
                    if failure == "live scratch replaced":
                        self.assertEqual((scratch.with_name("displaced-workload") / "buf1.wav").read_text(), "workload")
                    if failure == "foreign absent marker":
                        self.assertEqual((kept_audio / "absent").read_text(), "another-run")
                    else:
                        saved = kept_audio / ("displaced" if failure == "scratch replaced" else "original")
                        self.assertEqual(saved.stat().st_ino, scratch_id)
                        self.assertEqual((saved / "buf1.wav").read_text(), "original")
                    original = kept_data if failure == "data still kept" else data
                    self.assertEqual(original.stat().st_ino, data_id)
                    note = r.read_json(result["folder"] + "/restore-pending.json", {})
                    self.assertEqual(note["original_data_id"], result["original_data_id"])
                    self.assertIn("lost restore acknowledgement", note["error"])
                else:
                    self.assertEqual((data / "session").read_text(), "player")
                    self.assertEqual(data.stat().st_ino, data_id)
                    if scratch_id is None:
                        self.assertFalse(scratch.exists())
                    else:
                        self.assertEqual((scratch / "buf1.wav").read_text(), "original")
                        self.assertEqual(scratch.stat().st_ino, scratch_id)
                    self.assertFalse(kept_audio.exists())
                    self.assertIsNone(window)
                    self.assertEqual(r.load_script.call_count, 2)

    def test_meter_stop_error_retains_independent_recorder_and_consoles(self):
        from pathlib import Path
        from unittest.mock import Mock, patch
        import rig as rigmod
        import section8_load as load

        for error_type, reason in ((ConnectionError, "meter reply lost"), (norns.RigError, "unconfirmed: no 'rig8 meter off' line")):
            with self.subTest(reason=reason), tempfile.TemporaryDirectory() as folder:
                r = rigmod.Rig("offline", folder)
                run = "8/record-load-fixture"
                paths = [Path(r.evidence_path(run, name + ".txt")) for name in ("matron", "sclang")]
                wav = Path(folder, "remote.wav")
                wm.write_wav(wav, 8000, [[0.1] * 2400, [0.2] * 2400])
                process = Mock()
                process.poll.return_value = None
                r.record_start = Mock(return_value={"process": process, "remote": str(wav), "name": "record-load-0", "seconds": 1})
                r.device.fetch = shutil.copyfile
                r.device.ssh = Mock()
                r.listen = Mock(return_value=paths)
                def quiet(case=None):
                    if case is not None:
                        case["console_coverage"] = [{"start": 10., "end": 20., "matron": "observed", "sclang": "observed"}]
                    return [], []
                r.quiet = Mock(side_effect=quiet)
                r.sample = Mock(return_value={"t": 1})
                r.device.lua_value = Mock(return_value="true")

                def sc(command, **kw):
                    if command == load.SC_OFF:
                        if error_type is ConnectionError:
                            raise ConnectionError(reason)
                        return ""
                    if kw["until"] == "rig8 sclang end":
                        paths[1].write_text("rig8 sclang end\n")

                def lua(command, **kw):
                    if kw["until"] == "rig8 matron end":
                        paths[0].write_text("rig8 matron end\n")
                    return kw["until"]

                r.device.sc, r.device.lua = sc, lua
                case = {}
                with patch.object(load, "file_size", side_effect=[100, 100, 9000]), \
                        patch.object(load.time, "sleep"), patch.object(load.section1388, "tick_read", return_value=0), \
                        patch.object(load.section17, "read_counts", return_value={}):
                    with self.assertRaisesRegex(error_type, reason):
                        load.phase(r, run, 0, case)
                process.wait.assert_called_once()
                r.quiet.assert_called_once()
                self.assertTrue(case["done"])
                self.assertTrue(case["live_after"])
                self.assertEqual(case["console_marks"], [True, True])
                self.assertIn(reason, case["meter_stop_error"])
                self.assertEqual(case["wav"], run + "/record-load-0.wav")
                self.assertEqual((Path(folder) / case["wav"]).read_bytes(), wav.read_bytes())
                self.assertAlmostEqual(case["capture"]["seconds"], (9000 - 100) / 4 / 8000)

    def test_lost_set_aside_reply_restores_only_the_directory_this_run_started_with(self):
        import subprocess
        import section8_load as load
        from pathlib import Path
        for earlier in (False, True):
            for raised in (False, True):
                with tempfile.TemporaryDirectory() as folder:
                    root = Path(folder)
                    data = root / "dust/data/strata"
                    data.mkdir(parents=True)
                    (data / "player").write_text("saved")
                    original_inode = data.stat().st_ino
                    kept = data.with_name("strata-kept-2026-12-03")
                    if earlier:
                        kept.mkdir()
                        (kept / "other").write_text("older")
                    calls = []
                    class Rig:
                        @property
                        def device(self): return self
                        def ssh(self, command, check=True):
                            done = subprocess.run(["sh", "-ec", command], cwd=root, capture_output=True, text=True)
                            if check: done.check_returncode()
                            return done.stdout if check else (done.returncode, done.stdout)
                        def device_sh(self, command, **kw):
                            calls.append(command)
                            if command == "set-aside":
                                data.rename(kept)
                                if raised: raise OSError("reply lost after rename")
                                return 1, "connection lost"
                            kept.rename(data)
                            return 0, "restored"
                        def set_aside_window(self, kept): pass
                        def write_evidence(self, *args): pass
                        def load_script(self): calls.append("load")
                        def save_json(self, *args): pass
                        def verdict(self, *args, **kwargs): pass
                    try:
                        load.record_load(Rig())
                    except (norns.RigError, OSError):
                        pass
                    self.assertEqual(calls, [] if earlier else ["set-aside", "restore", "load"])
                    self.assertEqual(data.stat().st_ino, original_inode)
                    self.assertEqual((data / "player").read_text(), "saved")
                    if earlier: self.assertEqual((kept / "other").read_text(), "older")

    def test_two_runs_keep_independently_resolvable_results_and_audio(self):
        import rig as rigmod
        from pathlib import Path
        from unittest.mock import patch
        import section8_load as load
        with tempfile.TemporaryDirectory() as folder:
            r = rigmod.Rig("device.invalid", folder)
            r.device.ssh = lambda *a, **kw: (0, "") if kw.get("check") is False else "absent"
            r.device_sh = lambda *a, **kw: (0, "dust/data/strata-kept-2026-12-03")
            r.load_script = lambda: None
            r.verdict = lambda *a, **kw: None
            def measured(rig, out):
                section = out.get("folder", "8")
                path = Path(rig.evidence_path(section, "record-load-8.wav"))
                path.write_bytes(bytes([len(records)]))
                out["cases"]["8"] = {"wav": str(path.relative_to(folder))}
            records = []
            with patch.object(load, "data_folders", return_value={"dust/data/strata":"1:2"}), \
                    patch.object(load.norns, "require_no_window", lambda rig, what: None), \
                    patch.object(load, "owned_data", side_effect=["strata-kept-2026-12-03", "strata-kept-2026-12-03", None] * 2), \
                    patch.object(load, "measure", side_effect=measured):
                for _ in range(2):
                    load.record_load(r)
                    records.append(r.read_json("8/record-load.json", {}))
            for index, result in enumerate(records):
                self.assertEqual((Path(folder) / result["cases"]["8"]["wav"]).read_bytes(), bytes([index]))
                self.assertEqual(r.read_json(result["result_file"], None), result)

    def test_prerun_xruns_do_not_fail_the_switch_window(self):
        out = self.run_data()
        out["cases"]["8"]["samples"][0] = {"jack_cpu": 20, "xruns": 5, "t": 10}
        out["cases"]["8"]["cpu_during"][0]["xruns"] = 7
        self.assertIn("Pi 4 measured", judge.record_load(out, "8.1")[1])

    def test_missing_cpu_read_preserves_separate_verified_in_dwell_failures(self):
        for field, value in (("cpu", 95), ("xruns", 3)):
            out = self.run_data()
            during = out["cases"]["8"]["cpu_during"]
            during[10][field] = value
            del during[27]
            self.assertEqual(judge.record_load(out, "8.1")[0], "FAILED")

    def test_recording_load_reports_xruns_only_for_measured_dwells(self):
        for count, reading, cpu, verdict, expected in (
                (0, 0, 100, judge.FAILED, "xruns unmeasured"),
                (1, 0, 50, judge.NOT_YET, "0 xruns observed across 1/228 dwell ends"),
                (1, 3, 50, judge.FAILED, "3 xruns observed across 1/228 dwell ends"),
                (228, 0, 100, judge.FAILED, "observed CPU 100%, 0 xruns.")):
            with self.subTest(count=count, reading=reading, cpu=cpu):
                out = self.run_data()
                dwells = out["cases"]["1"]["cpu_during"][1:-1]
                dwells[0]["cpu"] = cpu
                dwells[0]["xruns"] = reading
                for row in dwells[count:]:
                    del row["xruns"]
                result, detail = judge.record_load(out, "8.1")
                self.assertEqual(result, verdict, detail)
                self.assertIn(expected, detail)
                if cpu == 100:
                    self.assertIn("observed CPU 100%", detail)
                if not count:
                    self.assertNotIn("0 xruns", detail)

    def test_absent_voice4_reads_do_not_erase_sustained_silence_on_voice1(self):
        for missing in ("levels", "postfade"):
            out = self.run_data()
            for row in out["cases"]["8"]["rows"]:
                row["levels"][0] = 0
                if missing == "levels":
                    row["levels"][3] = None
                else:
                    row["tails"][3] = 1
            verdict, detail = judge.record_load(out, "8.2")
            self.assertEqual(verdict, "FAILED")
            self.assertIn("silent taps [1]", detail)

    def test_allocation_fault_invalidates_control_and_verified_writers_identify_the_phase(self):
        fault = [["sclang.txt", "alloc failed", "alloc failed"]]
        out = self.run_data()
        out["cases"]["0"]["faults"] = fault
        for item in ("8.1", "8.2"):
            verdict, detail = judge.record_load(out, item)
            self.assertEqual(verdict, "NOT YET")
            self.assertIn("unverified", detail)
            self.assertIn("alloc", detail)
        out = self.run_data()
        out["cases"]["8"]["faults"] = fault
        del out["cases"]["8"]["requested_slots"]
        self.assertEqual(judge.record_load(out, "8.2")[0], "FAILED")
        del out["cases"]["8"]["rows"]
        self.assertIn("unverified", judge.record_load(out, "8.2")[1])

    def test_mixed_zero_missing_and_audible_baseline_taps_are_independent(self):
        out = self.run_data()
        for row in out["cases"]["0"]["rows"]:
            row["levels"][2] = None
            row["levels"][3] = 0.0
        for row in out["cases"]["8"]["rows"]:
            row["levels"][0] = row["levels"][2] = row["levels"][3] = 0.0
        verdict, text = judge.record_load(out, "8.2")
        self.assertEqual(verdict, "FAILED")
        self.assertIn("8 writer(s): silent taps [1]", text)
        self.assertIn("0 writer(s): silent taps [4]", text)
        self.assertIn("tap levels for voices [3]", text)
        for row in out["cases"]["8"]["rows"]:
            row["levels"][0] = 0.1
        verdict, text = judge.record_load(out, "8.2")
        self.assertEqual(verdict, "NOT YET")
        self.assertIn("unverified", text)

    def test_a_ticker_that_missed_the_known_stall_cannot_credit_the_real_windows(self):
        out = self.run_data()
        out["stall_proof"]["gap_s"] = 0.001
        self.assertIn("unverified", judge.record_load(out, "8.1")[1])

    def test_capture_uses_only_frames_written_between_the_live_file_reads(self):
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "load.wav")
            signal = [0.5]*10 + [0.0]*10 + [0.75]*10
            wm.write_wav(path, 1000, [signal, signal])
            # Include an odd-sized, padded RIFF chunk: the data need not start at byte 44.
            with open(path, "rb") as handle:
                data = handle.read()
            junk = b"JUNK" + struct.pack("<I", 3) + b"abc\x00"
            with open(path, "wb") as handle:
                handle.write(data[:4] + struct.pack("<I", len(data)-8+len(junk)) + data[8:36] + junk + data[36:])
            offset = 44 + len(junk)
            _, channels = wm.read_wav(path, byte_window=(offset+40, offset+80))
            self.assertEqual(channels, [[0.0]*10, [0.0]*10])
            with self.assertRaises(ValueError):
                wm.read_wav(path, byte_window=(44, offset+20))

    def test_raw_server_rows_keep_each_array_in_its_own_order(self):
        import section8_load as load
        rows = load.parse_rows(["1525.300 rig8row 12.5 1,0 0.5,0.5 1,1 1,0 999,-1 0.05,0 0,1",
                                "1525.302 rig8row wrong data"])
        self.assertEqual(rows, [{"t": 12.5, "sources": [1, 0], "sizes": [.5, .5], "running": [1, 1],
                                 "loops": [1, 0], "heads": [999, -1], "levels": [.05, 0], "tails": [0, 1]}])

    def test_each_item_fails_on_its_own_observed_fault(self):
        self.assertTrue(hasattr(judge, "record_load"))
        for failure, item in (("xrun", "8.1"), ("cpu", "8.1"), ("dropout", "8.1"),
                              ("silent tap", "8.2"), ("allocation", "8.2")):
            out = self.run_data()
            case = out["cases"]["8"]
            if failure == "xrun": case["cpu_during"][1]["xruns"] = 1
            if failure == "cpu": case["cpu_during"][1]["cpu"] = 99
            if failure == "dropout": case["capture"]["channels"][0]["dropouts"] = [[2, 0.1]]
            if failure == "silent tap":
                for row in case["rows"]: row["levels"][3] = 0
            if failure == "allocation": case["faults"] = [["sc.txt", "alloc failed", "alloc failed"]]
            self.assertEqual(judge.record_load(out, item)[0], "FAILED", failure)

    def test_missing_reads_and_a_live_silence_control_are_inconclusive(self):
        self.assertTrue(hasattr(judge, "record_load"))
        for key in ("samples", "capture", "gap_s", "console_marks", "console_coverage", "rows", "done", "bytes_before", "live_after"):
            out = self.run_data()
            del out["cases"]["1"][key]
            self.assertIn("unverified", judge.record_load(out, "8.1")[1], key)
        out = self.run_data()
        out["quiet_levels"] = [[0.1] * 7]
        self.assertIn("unverified", judge.record_load(out, "8.2")[1])


class VportProof(unittest.TestCase):
    def test_proof_requires_both_consoles_through_all_seven_fixtures(self):
        from pathlib import Path
        from unittest.mock import Mock, patch
        import norns
        import rig as rigmod
        import technique5 as t

        for case in ("covered", "no listeners", "missing sclang", "sclang gap", "console fault"):
            with self.subTest(case=case), tempfile.TemporaryDirectory() as folder:
                rig = rigmod.Rig("offline", folder)
                rig.write_json_atomic("expected.json", {"commit": "test", "set_aside": "strata-kept-2026-12-06"})
                rig.device = Mock()
                rig.device.lua_value.return_value = "true"
                rig.console_start = 10
                ports = [] if case == "no listeners" else [norns.LUA_PORT, norns.SC_PORT]
                for port in ports:
                    if case == "missing sclang" and port == norns.SC_PORT:
                        continue
                    path = Path(folder, str(port) + ".txt")
                    lines = ["9 rig-console: listening to offline:%d" % port]
                    if port == norns.SC_PORT and case == "sclang gap":
                        lines.extend(["12 rig-console: lost", "13 rig-console: listening to offline:%d" % port])
                    if port == norns.SC_PORT and case == "console fault":
                        lines.append("12 alloc failed")
                    path.write_text("\n".join(lines + ["21 rig-console: drained"]), encoding="utf-8")
                    rig.listeners.append(Mock(port=port, path=str(path)))
                with (patch.object(rig, "listen"), patch.object(t, "recover"),
                      patch.object(t, "collect", side_effect=[{"token": str(i), "proved": True} for i in range(7)]),
                      patch.object(rigmod.time, "time", return_value=20)):
                    status = t.proof(rig)
                out = rig.read_json("proof5/technique5-proof.json", {})
                self.assertEqual(status, 0 if case == "covered" else 1)
                self.assertIs(out["proved"], case == "covered")
                self.assertEqual(len(out["fixtures"]), 7)
                self.assertTrue(all(packet["proved"] for packet in out["fixtures"]))
                self.assertEqual(bool(out["faults"]), case == "console fault")
                self.assertEqual(out["console_coverage"][0]["start"], 10)
                self.assertEqual(out["console_coverage"][0]["end"], 20)
                self.assertEqual(bool(judge.console_gaps(out)), case not in ("covered", "console fault"))

    def test_markers_require_the_exact_asymmetric_cells_and_three_refreshes(self):
        import technique5 as t
        for kind, w, h in [("grid", 8, 16), ("arc", 64, 4)]:
            def rows(first, second):
                a = [list("0" * w) for _ in range(h)]
                a[0][1], a[-1][56 if kind == "arc" else w - 2] = first, second
                return ["".join(row) for row in a]
            records = [{"label": k, "rows": r, "seq": n, "time": n, "refreshed": n}
                       for n, (k, r) in enumerate([("marker", rows("7", "d")),
                                                   ("broken_marker", rows("0", "d")),
                                                   ("dark", rows("0", "0"))], 1)]
            self.assertTrue(t.marker_proof(kind, w, h, records))
            for altered in (records[:-1], [records[0], records[0], records[2]],
                            [dict(records[0], seq=2), *records[1:]],
                            [dict(records[0], rows=rows("d", "7")), *records[1:]]):
                self.assertFalse(t.marker_proof(kind, w, h, altered))

    def test_replay_all_layouts_through_host_collection_and_corrupt_each_gesture(self):
        import copy
        import resource
        import subprocess
        import technique5 as t
        from types import SimpleNamespace
        from unittest.mock import patch

        def cap():
            resource.setrlimit(resource.RLIMIT_AS, (4000000 * 1024, 4000000 * 1024))

        run = subprocess.run(["lua", "test/run.lua", "--jobs", "1", "device_vport_test"],
                             cwd=os.path.join(HERE, "../.."), preexec_fn=cap,
                             env=dict(os.environ, STRATA_TEST_VPORT_FRAMES="1"),
                             capture_output=True, text=True, timeout=75)
        self.assertEqual(run.returncode, 0, run.stdout[-3000:] + run.stderr)
        recordings = {}
        chunk = None
        for line in run.stdout.splitlines():
            if line.startswith("@fixture "):
                _, layout, summary = line.split(" ", 2)
                chunk = [] if "status=done" in summary else None
                if chunk is not None:
                    recordings[layout] = (summary, chunk)
            elif line.startswith("@record ") and chunk is not None:
                chunk.append(line[len("@record "):])
        self.assertEqual(len(recordings), 5)
        for kind, w, h, layout in t.FIXTURES:
            summary, lines = recordings[layout]

            class Device:
                def lua_value(self, expression):
                    if ".start(" in expression:
                        return "running"
                    if ".summary(" in expression:
                        return summary
                    if ".restored" in expression:
                        return "true"
                    return "done"

                def lua(self, command, wait, until):
                    first, last = map(int, re.search(r"for i=(\d+),(\d+)", command).groups())
                    prefix = until.split("end-")[0]
                    return "\n".join([prefix + str(i) + " " + lines[i-1] for i in range(first,last+1)] + [until])

            with tempfile.TemporaryDirectory() as folder, patch.object(t.time, "sleep"):
                rig = SimpleNamespace(device=Device(), evidence_path=lambda section, n: os.path.join(folder, n),
                                      save_json=lambda *args: None, write_json_atomic=lambda *args: None)
                packet = t.collect(rig, kind, w, h, layout, "gestures")
                self.assertTrue(packet["proved"], (layout, packet.get("failure"), packet["summary"]))
                frames, inputs = packet["frames"][3:], packet["inputs"]
                for frame in frames:
                    self.assertTrue(os.path.getsize(os.path.join(folder, frame["png"])) > 20)
                for n in range(len(inputs)):
                    broken = copy.deepcopy(inputs)
                    broken[n]["c"] = 99999
                    self.assertFalse(t.gesture_proof(kind,w,h,frames,broken), (layout,n))
                for n, frame in enumerate(frames):
                    for key, bad in (("inputs", -1), ("seq", -1), ("time", -1)):
                        damaged = copy.deepcopy(frames)
                        damaged[n][key] = bad
                        self.assertFalse(t.gesture_proof(kind,w,h,damaged,inputs), (layout,n,key))
                if kind == "arc":
                    for k in ("voice_press", "voice_release"):
                        next(f for f in frames if f["label"] == k)["active"] = "garbage"
                    self.assertFalse(t.gesture_proof(kind,w,h,frames,inputs))

    def test_lost_runner_restores_only_its_journaled_session(self):
        from types import SimpleNamespace
        import technique5 as t
        token = "ab" * 12
        record = {"token": token, "state": "requested"}
        for busy, own, restored in ((True, True, True), (False, True, True), (False,False,False),
                                    (True,False,False), (True,True,False)):
            stopped, saved = [], {}
            def read(expr):
                if ".busy()" in expr:
                    return str(busy).lower()
                if ".owns(" in expr:
                    return str(own).lower()
                if ".stop(" in expr:
                    stopped.append(expr)
                    return "failed"
                return "rig: fixture restored=" + str(restored).lower()
            rig = SimpleNamespace(read_json=lambda *a: record, device=SimpleNamespace(lua_value=read),
                                  save_json=lambda _, name, value: saved.update({name: value}),
                                  write_json_atomic=lambda name, value: saved.update({name: value}))
            if busy and not (own and restored):
                with self.assertRaises(norns.RigError):
                    t.recover(rig)
                self.assertNotIn("proof5-owner.json", saved)
            else:
                t.recover(rig)
                self.assertEqual(saved["proof5-owner.json"]["confirmed"], restored)
            self.assertEqual(bool(stopped), own)

    def test_fresh_owned_cleanup_and_complete_input_delivery_required(self):
        import technique5 as t
        r = {"status": "failed", "restored": "true", "error": "watchdog_expired",
             "layout": "128h", "events": "0", "marks": "3"}
        self.assertTrue(t.recovery_proof(r, "abandon"))
        for field in ("status", "restored", "error", "layout", "events", "marks"):
            self.assertFalse(t.recovery_proof(dict(r, **{field: ""}), "abandon"))
        good = [{"a": "key", "b": 1, "c": 1, "started": 1.2, "ended": 1.3, "deliveries": 1}]
        self.assertTrue(t.input_proof(good))
        for bad in ([], [dict(good[0], deliveries=2)], [dict(good[0], ended=0)]):
            self.assertFalse(t.input_proof(bad))


class Technique6(unittest.TestCase):
    """The standard tier forced and the CM3 proxy (section7.py)."""

    @unittest.skipUnless(shutil.which("lua"), "the type sweep uses the Lua parameter actions")
    def test_type_costs_preserves_each_voices_attack_across_the_sweep_and_restore(self):
        import subprocess
        from unittest.mock import Mock, patch
        rig = Mock()
        rig.device.lua_value.side_effect = ["resonator,karplus", "1:1,2:1,3:1,4:1,5:1,6:1,7:1", "1", "6", "6"]
        rig.quiet.return_value = ([], [])
        with patch.object(section7, "limit_cpus", return_value=True), patch.object(section7, "cpus_limited", return_value=True), \
                patch.object(section7, "xrun_count", side_effect=[0, 1, 0, 0, 0, 1]), patch.object(section7.time, "sleep"):
            section7.type_costs(rig)
        commands = [call.args[0] for call in rig.report.call_args_list]
        start = """
arg[0] = "test/type_costs_test.lua"
package.path = "test/?.lua;" .. package.path
local h = require("helpers")
local context = h.load_strata()
h.finish_startup(context)
rig = dofile("test/device/driver.lua")
for v = 1, 7 do params:set("v" .. v .. "_attack", v + 1) end
"""
        check = 'for v = 1, 7 do assert(math.abs(params:get("v" .. v .. "_attack") - (v + 1)) < 1e-8) end'
        program = start + "\n".join(command + "\n" + check for command in commands) + "\nh.remove_tree(h.data_root)"
        run = subprocess.run(["lua", "-"], cwd=os.path.join(HERE, "..", ".."), input=program, text=True,
                             capture_output=True, timeout=30, env=screens.lua_environment())
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)

    def test_the_cpu_limit_holds_only_when_every_core_is_at_or_under_it(self):
        self.assertTrue(startup.cpu_limited([["performance", 600000]] * 4, 600000))
        self.assertFalse(startup.cpu_limited([["performance", 600000]] * 3 + [["performance", 1500000]], 600000))

    def test_the_tier_running_must_be_the_one_forced(self):
        self.assertTrue(section7.tier_running({"tier": "standard", "slot_seconds": "16"}, "standard", 16))
        self.assertFalse(section7.tier_running({"tier": "high", "slot_seconds": "16"}, "standard", 16))
        self.assertFalse(section7.tier_running({"tier": "high", "slot_seconds": "16"}, "high", 60))

    def test_only_a_compute_module_3_board_can_show_auto_s_choice(self):
        self.assertTrue(section7.is_cm3("Raspberry Pi Compute Module 3 Plus Rev 1.0"))
        self.assertFalse(section7.is_cm3("Raspberry Pi 4 Model B Rev 1.5"))

    def test_7_1_is_not_done_on_another_board(self):
        verdict, what = judge.tier_auto({"model": "Raspberry Pi 4 Model B Rev 1.5", "auto_tier": "high"})
        self.assertEqual(verdict, "NOT DONE")
        self.assertIn("CM3", what)
        self.assertEqual(judge.tier_auto({"model": "Raspberry Pi Compute Module 3 Rev 1.0", "auto_tier": "standard",
                                          "slot_seconds": "16"})[0], "PASSED")

    def workload(self, item):
        voices = [{"source": 0, "voice": {"gate": 1}, "grain": {"def": "strataGrainRing", "gate": 1, "grainSize": 0.5},
                   "mix": {"voiceMute": 0}} for _ in range(7)]
        if item == "7.4":
            voices[0].update(source=1, voice=None,
                             grain={"def": "strataGrainBuf", "gate": 1, "reverseProb": 0.5, "pitchJitter": 6,
                                    "bufnumL": 100, "bufnumR": 101, "bufFrames": 48000},
                             mix={"voiceMute": 0, "filterType": 2, "filterFreq": 800, "filterRes": 0.5, "filterMix": 1})
        return {"running": "1111111", "slot_buffers": [100, 101], "voices": voices}

    def proxy_out(self, item="7.2"):
        return {"tier": "standard", "cpu_limited": True, "jack_cpu_max": 70.0, "xruns": 0, "faults": [],
                "listen": {"silent": [False, False], "dropouts": [0, 0], "zero_runs": [0, 0],
                           "dropouts_measurable": [True, True]},
                "console_coverage": [{"start": 1, "end": 31, "matron": "observed", "sclang": "observed"}],
                "workload_before": self.workload(item), "workload_after": self.workload(item),
                "voices_silent": [], "probe": {"engine": True, "missing": []}}

    def test_quiet_stereo_and_missing_channel_listens_cannot_clear_section7(self):
        samples = sine(220, 1, amp=0.00001, phase=math.pi / 2, rate=8000)
        samples[111] = 0.01
        class Recorder:
            def record(self, *args):
                return None, wm.analyze([samples, samples], 8000)
        listen = section7.listen(Recorder(), "quiet")
        self.assertEqual(listen["silent"], [False, False])
        self.assertEqual(listen["dropouts"], [0, 0])
        for item in ("7.2", "7.4"):
            good = self.proxy_out(item)
            self.assertEqual(judge.cm3_load(dict(good, listen=listen), item)[0], judge.NOT_YET)
            self.assertEqual(judge.cm3_load(dict(good, listen=listen, xruns=9), item)[0], judge.FAILED)
            for key in ("silent", "dropouts", "zero_runs"):
                partial = dict(listen, **{key: [True] if key == "silent" else [1]})
                self.assertEqual(judge.cm3_load(dict(good, listen=partial), item)[0], judge.FAILED)
            for key, values in (("dropouts_measurable", [True]), ("silent", []), ("dropouts", [0, None]),
                                ("zero_runs", "00")):
                partial = dict(good["listen"], **{key: values})
                self.assertEqual(judge.cm3_load(dict(good, listen=partial), item)[0], judge.NOT_YET)
            old = dict(good["listen"])
            old.pop("dropouts_measurable")
            self.assertEqual(judge.cm3_load(dict(good, listen=old), item)[0], judge.NOT_YET)
        self.assertEqual(listen["dropouts_measurable"], [False, False])

    def test_partial_listen_keeps_an_independently_measured_interruption(self):
        class Recorder:
            def record(self, *args):
                return None, {"channels": [{"silent": False}, {"zero_runs": [[1, 0.1]]}]}
        listen = section7.listen(Recorder(), "partial")
        self.assertEqual(listen["zero_runs"], [None, 1])
        self.assertEqual(judge.cm3_load(dict(self.proxy_out(), listen=listen), "7.2")[0], judge.FAILED)

    def test_workload_at_both_edges_of_cpu_and_listen(self):
        for item in ("7.2", "7.4"):
            self.assertEqual(judge.cm3_load(self.proxy_out(item), item)[0], judge.PROXY)
            for edge in ("workload_before", "workload_after"):
                out = self.proxy_out(item)
                del out[edge]
                self.assertEqual(judge.cm3_load(out, item)[0], judge.NOT_YET)
                out[edge] = self.workload(item)
                out[edge]["running"] = "1000000"
                self.assertEqual(judge.cm3_load(out, item)[0], judge.NOT_YET)
                out[edge]["running"] = "1111111"
                out[edge]["voices"][6]["voice"]["gate"] = 0
                self.assertEqual(judge.cm3_load(out, item)[0], judge.NOT_YET)
                out["probe"]["missing"] = [3]
                self.assertEqual(judge.cm3_load(out, item)[0], judge.FAILED)
        for role, field, wrong in (("grain", "reverseProb", 0), ("grain", "pitchJitter", 0),
                                   ("grain", "bufFrames", 0), ("grain", "bufnumR", 100),
                                   ("mix", "filterType", 0), ("mix", "filterMix", 0), ("mix", "voiceMute", 1)):
            out = self.proxy_out("7.4")
            out["workload_after"]["voices"][0][role][field] = wrong
            self.assertEqual(judge.cm3_load(out, "7.4")[0], judge.NOT_YET, (role, field))
        self.assertEqual(judge.cm3_load(self.proxy_out("7.2"), "7.4")[0], judge.NOT_YET)

    def test_measured_workload_uses_the_server_and_brackets_cpu_and_sound(self):
        from unittest.mock import patch
        events = []
        class Rig:
            def status(self):
                events.append("status")
                return {"running": "1111111", "tier": "standard", "slot_seconds": "16"}

            def sc(self, text, wait, until):
                events.append("node read")
                self.query = text
                mark = until.split()[0]
                edge = ["%s slot 100 101" % mark]
                state = self.reference
                for i, voice in enumerate(state["voices"]):
                    edge.append("%s source %d %d" % (mark, i, voice["source"]))
                    for role in ("grain", "voice", "mix"):
                        node = voice[role]
                        fields = ("absent" if node is None else node.get("def", "node") + " " + " ".join(
                            "%s %s" % (k, v) for k, v in node.items() if k != "def"))
                        edge.append("%s node %d %s %s" % (mark, i, role, fields))
                return "\n".join(edge + [until])

            def probe_engine(self, section):
                events.append("probe")
                return {"engine": True, "missing": []}
        rig = Rig()
        rig.device = rig
        rig.reference = self.workload("7.4")
        with patch.object(section7, "cpus_limited", return_value=True), \
             patch.object(section7, "window", side_effect=lambda r: events.append("CPU") or {}), \
             patch.object(section7, "listen", side_effect=lambda r, n: events.append("audio") or {}):
            out = section7.measure(rig, "7.4", "buffer")
        self.assertEqual(events, ["status", "node read", "CPU", "audio", "status", "node read", "probe"])
        self.assertIn("/s_get", rig.query)
        for edge in ("workload_before", "workload_after"):
            self.assertTrue(judge.section7_workload(out[edge], "7.4"), out[edge])

    def test_unread_section7_recording_keeps_cpu_workload_probe_and_verdict(self):
        from subprocess import TimeoutExpired
        from unittest.mock import Mock, patch
        idle = {"tier": "standard", "slot_seconds": "16", "core_limits_khz": [600000] * 4,
                "running": "0000000", "server_voice_nodes": 0, "record_nodes": 0, "held_notes": 0,
                "cutting_notes": 0, "tour": "false", "patterns": "false", "fading": "false"}
        control = {"before": idle, "after": idle, "window_s": 30, "xruns": 0}
        for item in ("7.2", "7.4"):
            for error in (norns.RigError("recorder unavailable"), TimeoutExpired("jack_rec", 70),
                          struct.error("truncated WAV fmt"), OSError("missing WAV")):
                with self.subTest(item=item, error=error):
                    rig = Mock()
                    rig.status.return_value = {"tier": "standard"}
                    rig.record.side_effect = error
                    rig.probe_engine.return_value = {"engine": True, "missing": []}
                    rig.quiet.return_value = ([], [])
                    with patch.object(section7, "cpus_limited", return_value=True), \
                         patch.object(section7, "workload_state", return_value=self.workload(item)) as edges, \
                         patch.object(section7, "window", return_value={"jack_cpu_max": 99., "xruns": 81,
                                                                         "window_s": 20}):
                        out = section7.measure(rig, item, "unread")
                    out["console_coverage"] = self.proxy_out()["console_coverage"]
                    section7.finish(rig, item, "unread", out, control)
                    self.assertEqual((out["jack_cpu_max"], out["xruns"]), (99., 81))
                    self.assertIn(str(error), out["listen"]["read_error"])
                    self.assertEqual(edges.call_count, 2)
                    rig.probe_engine.assert_called_once_with(section7.SECTION)
                    rig.quiet.assert_called_once_with(out)
                    rig.save_json.assert_called_once_with(section7.SECTION, "unread", out)
                    self.assertEqual(rig.verdict.call_args.args[:2], (item, judge.FAILED))
                    out["jack_cpu_max"] = 10
                    self.assertEqual(judge.cm3_load(out, item)[0], judge.FAILED)
                    out["xruns"] = 0
                    self.assertEqual(judge.cm3_load(out, item)[0], judge.NOT_YET)

    def test_7_3_unread_solo_preserves_other_voices_and_unmutes(self):
        from unittest.mock import Mock, patch
        rig = Mock()
        rig.status.return_value = {"tier": "standard"}
        rig.probe_engine.return_value = {"engine": True, "missing": []}
        def record(seconds, name, section, keep=False):
            if name in ("switches", "switches-v2"):
                raise ValueError("missing WAV data " + name)
            level = -95 if name.endswith("v5") else -20
            return None, {"channels": [{"peak_db": level, "rms_db": level, "silent": level < -90}] * 2}
        rig.record.side_effect = record
        with patch.object(section7, "cpus_limited", return_value=True), \
             patch.object(section7, "window", return_value={}), patch.object(section7.time, "sleep"):
            out = section7.measure(rig, "7.3", "switches", alone=True)
        self.assertEqual(out["voices_silent"], [5])
        self.assertNotIn(2, out["solo_channels"])
        self.assertIn("missing WAV data switches-v2", out["solo_errors"][2])
        self.assertEqual(out["voice_db"][7], [-20, -20])
        self.assertIn("mute_all(false)", rig.report.call_args.args[0])
        rig.probe_engine.assert_called_once_with(section7.SECTION)
        self.assertEqual(judge.cm3_load(out, "7.3")[0], judge.FAILED)

    def test_unread_status_keeps_engine_and_audio_faults(self):
        from unittest.mock import Mock, patch
        rig = Mock()
        rig.status.side_effect = norns.RigError("no status")
        rig.device.sc.return_value = ""
        rig.probe_engine.return_value = {"engine": True, "missing": [1]}
        with patch.object(section7, "cpus_limited", return_value=True), \
             patch.object(section7, "window", return_value={"jack_cpu_max": 45, "xruns": 0}), \
             patch.object(section7, "listen", return_value=self.proxy_out()["listen"]):
            out = section7.measure(rig, "7.2", "status-lost")
        self.assertEqual(judge.cm3_load(out, "7.2")[0], judge.FAILED)
        out["probe"]["missing"] = []
        self.assertEqual(judge.cm3_load(out, "7.2")[0], judge.NOT_YET)

    def test_7_2_is_a_proxy_when_clean_under_the_limit_and_fails_over_85_percent(self):
        self.assertEqual(judge.cm3_load(self.proxy_out(), "7.2")[0], "PROXY")
        self.assertEqual(judge.cm3_load(dict(self.proxy_out(), jack_cpu_max=91.0), "7.2")[0], "FAILED")
        self.assertEqual(judge.cm3_load(dict(self.proxy_out(), xruns=3), "7.2")[0], "FAILED")
        self.assertEqual(judge.cm3_load(dict(self.proxy_out(), cpu_limited=False), "7.2")[0], "FAILED")
        self.assertEqual(judge.cm3_load(dict(self.proxy_out(), tier="high"), "7.2")[0], "FAILED")

    def test_a_run_uses_its_own_stopped_30s_control_despite_another_file(self):
        import rejudge
        class OlderRun:
            def read_json(self, name, default):
                return {"600_stopped": 1000} if name.endswith("xr600.json") else default

        idle = {"tier": "standard", "slot_seconds": "16", "running": "0000000",
                "tour": "false", "patterns": "false", "fading": "false",
                "core_limits_khz": [600000] * 4, "server_voice_nodes": 0, "record_nodes": 0, "held_notes": 0, "cutting_notes": 0}
        control = {"before": idle, "after": idle, "window_s": 30, "xruns": 0}
        workload = dict(self.proxy_out(), xruns=3, window_s=20, idle_control=control)
        run = rejudge.cm3("7.2", "seven-synths")[2]
        self.assertEqual(run(OlderRun(), workload)[0], judge.FAILED)
        self.assertEqual(run(OlderRun(), dict(workload, xruns=0))[0], judge.PROXY)
        for broken in (None, {}, dict(control, window_s=29), dict(control, xruns=None),
                       dict(control, before=dict(idle, tier="high")), dict(control, after=dict(idle, running="1000000")),
                       dict(control, after=dict(idle, server_voice_nodes="1")),
                       dict(control, before=dict(idle, core_limits_khz=[600000, 600000, 1500000, 600000]))):
            with self.subTest(control=broken):
                verdict, reason = run(OlderRun(), dict(workload, idle_control=broken))
                self.assertEqual(verdict, judge.NOT_YET, reason)
                self.assertIn("idle control", reason)
        self.assertEqual(run(OlderRun(), dict(workload, idle_control=None, jack_cpu_max=99))[0], judge.FAILED)
        legacy = dict(workload)
        del legacy["idle_control"]
        verdict, reason = run(OlderRun(), legacy)
        self.assertEqual(verdict, judge.NOT_YET)
        self.assertIn("idle control", reason)

    def test_section_7_fails_under_the_proxy_against_its_idle_background_with_the_sweep(self):
        background = {"xruns": 2, "window_s": 30, "mhz": 600}
        sweep = {"600": 208, "700": 303, "800": 1, "900": 1, "1000": 1, "1200": 0, "1500": 0}
        out = dict(self.proxy_out(), xruns=753, window_s=20, background=background, sweep=sweep)
        verdict, what = judge.cm3_load(out, "7.2")
        self.assertEqual(verdict, "FAILED")
        self.assertIn("fails under the proxy: 753 xruns in 20 s against the idle background's 1.3", what)
        self.assertIn("600 MHz 208, 700 MHz 303, 800 MHz 1", what)
        # within the background's own spread (3 sigma of a Poisson count, and one): not a failure
        self.assertEqual(judge.cm3_load(dict(out, xruns=4), "7.2")[0], "PROXY")
        self.assertEqual(judge.cm3_load(dict(out, xruns=6), "7.2")[0], "FAILED")

    def applied_switches(self):
        sources = (0, 1, 9, 11, 0, 1, 9, 11, 0, 1, 0)
        changes = {}
        for voice in range(1, 8):
            entries = []
            for r, src in enumerate(sources):
                tick = r * 1050 + ((voice - 1) * 150 if r not in (0, 10) else 0)
                entries.append([src, 0.5, tick, tick + 50])
            changes[str(voice)] = entries
        return {"source_changes": changes,
                "solo_channels": {str(v): [{"rms_db": -20, "peak_db": -10},
                                            {"rms_db": -21, "peak_db": -11}] for v in range(1, 8)}}

    def test_7_3_batched_engine_changes_cannot_qualify_as_the_fast_stagger(self):
        good = dict(self.proxy_out(), switches_done=True, grain_size_raw=[1] * 7,
                    voice_db={str(v): [-20, -21] for v in range(1, 8)}, **self.applied_switches())
        for batched in (True, False):
            rows = {}
            for v in range(1, 8):
                entries = []
                for i, source in enumerate((0, 1, 9, 11, 0, 1, 9, 11, 0, 1, 0)):
                    offset = 0 if batched or i in (0, 10) else (v - 1) * 150
                    tick = i * 1050 + offset
                    entries.append([source, 0.5, tick, tick + 50])
                rows[str(v)] = entries
            verdict, what = judge.cm3_load(dict(good, source_changes=rows), "7.3")
            self.assertEqual(verdict, judge.NOT_YET if batched else judge.PROXY, what)

    def test_all_63_staggered_changes_share_a_possible_150_ms_schedule(self):
        for pace, qualifies in ((100, False), (150, True), (200, False)):
            trace = self.applied_switches()["source_changes"]
            for voice in range(1, 8):
                for r, entry in enumerate(trace[str(voice)]):
                    edge = r * 7 + (voice - 1 if r not in (0, 10) else 0)
                    when = edge * pace
                    entry[2:] = [when - 25, when + 25]
            self.assertEqual(judge.applied_stagger(trace), qualifies, pace)

    def test_7_3_needs_the_switches_seven_max_sizes_and_seven_stereo_solos(self):
        complete = dict(self.proxy_out(), switches_done=True, grain_size_raw=[1] * 7,
                        voice_db={str(v): [-20, -21] for v in range(1, 8)}, **self.applied_switches())
        self.assertEqual(judge.cm3_load(complete, "7.3")[0], judge.PROXY)
        for change in ({"switches_done": False}, {"switches_done": None}, {"grain_size_raw": [1] * 6},
                       {"grain_size_raw": [1] * 6 + [0.75]}, {"grain_size_raw": None, "grain_size": "0.5"},
                       {"voice_db": {}}, {"voices_silent": None},
                       {"voice_db": dict(complete["voice_db"], **{"6": [-21, None]})}):
            with self.subTest(change=change):
                self.assertEqual(judge.cm3_load(dict(complete, **change), "7.3")[0], judge.NOT_YET)
        self.assertEqual(judge.cm3_load(dict(complete, switches_done=False, voices_silent=[5]), "7.3")[0],
                         judge.FAILED)

    def test_7_3_fails_on_a_silent_voice_whatever_a_full_speed_figure_says(self):
        # no file of another run excuses a silent voice (#1406: the sweep's figure, which no step writes)
        out = dict(self.proxy_out(), voices_silent=[5, 7], full_speed_silent=[3, 6],
                   switches={"lua_sent": 7616, "sclang_received": 7330})
        verdict, what = judge.cm3_load(out, "7.3")
        self.assertEqual(verdict, "FAILED", what)
        self.assertIn("voices silent alone: [5, 7]", what)
        self.assertNotIn("not the proxy's", what)

    def test_7_3_fails_on_a_silent_voice_or_an_alloc_failure(self):
        complete = dict(self.proxy_out(), switches_done=True, grain_size_raw=[1] * 7,
                        voice_db={str(v): [-20, -21] for v in range(1, 8)}, **self.applied_switches())
        self.assertEqual(judge.cm3_load(complete, "7.3")[0], "PROXY")
        self.assertEqual(judge.cm3_load(dict(self.proxy_out(), voices_silent=[4]), "7.3")[0], "FAILED")
        faults = [["sclang-1.txt", "alloc failed", "alloc failed, increase server's memory allocation"]]
        self.assertEqual(judge.cm3_load(dict(self.proxy_out(), faults=faults), "7.3")[0], "FAILED")

    def test_17_10_requires_mirror_halo_playing_its_readers_for_the_minute(self):
        voices = [{"source": s, "running": int(i < 3), "voice_synth": int(i == 0)}
                  for i, s in enumerate([0, 10, 10, 0, 0, 0, 0])]
        for voice, kind in zip(voices, (5, 1, 5)):
            voice["type"] = kind
        state = {"name": "halo", "scene": "1", "fading": "false", "tour": "false", "running": "1110000",
                 "engine_voices": voices, "reader_grains": [[0.4, 64], [0.5, 52]]}
        complete = dict(self.proxy_out(), scene="halo", loaded_sets=["mirror"], window_s=60,
                        halo_before=state, halo_after=state)
        capture = {"ready_s": 1, "ready_bytes": [1000, 2000], "cpu_s": [5, 65],
                   "end_bytes": [220000, 230000], "file_bytes": 280044, "frames": [70000, 70000], "rate": 1000}
        complete["listen"]["dropouts_measurable"] = [True, True]
        complete.update(audio_capture=capture, inner_listen=complete["listen"])
        for broken in ({}, dict(capture, frames=[10000, 10000])):
            self.assertEqual(judge.cm3_load(dict(complete, audio_capture=broken), "17.10")[0], judge.NOT_YET)
        for key in ("silent", "zero_runs", "dropouts"):
            missing = dict(complete["listen"], **{key: [None, None]})
            self.assertEqual(judge.cm3_load(dict(complete, inner_listen=missing), "17.10")[0], judge.NOT_YET)
        for value in (None, [False, True], [True, False], [True, None]):
            quiet = dict(complete["listen"], dropouts_measurable=value)
            self.assertEqual(judge.cm3_load(dict(complete, inner_listen=quiet), "17.10")[0], judge.NOT_YET)
            self.assertEqual(judge.cm3_load(dict(complete, inner_listen=dict(quiet, silent=[True, False])),
                                            "17.10")[0], judge.FAILED)
        gap = dict(complete["listen"], zero_runs=[0, 1])
        self.assertEqual(judge.cm3_load(dict(complete, listen=gap, inner_listen=gap), "17.10")[0], judge.FAILED)
        self.assertEqual(judge.cm3_load(dict(complete, listen=gap), "17.10")[0], judge.NOT_YET)
        self.assertEqual(judge.cm3_load(complete, "17.10")[0], judge.PROXY)
        for change in ({"scene": "wrong-scene"}, {"loaded_sets": ["cuts"]}, {"window_s": 10},
                       {"halo_after": dict(state, name="loopback")}, {"halo_after": dict(state, tour="true")},
                       {"halo_before": dict(state, running="1010000")},
                       {"halo_after": dict(state, engine_voices=voices[:1] + [dict(voices[1], source=0)] + voices[2:])},
                       {"halo_before": None}, {"loaded_sets": None}):
            with self.subTest(change=change):
                self.assertEqual(judge.cm3_load(dict(complete, **change), "17.10")[0], judge.NOT_YET)
        # A noisy run of another scene cannot establish that halo overran.
        self.assertEqual(judge.cm3_load(dict(complete, scene="other", xruns=900), "17.10")[0], judge.NOT_YET)
        legacy = dict(self.proxy_out(), scene="halo", window_s=60)
        self.assertEqual(judge.cm3_load(legacy, "17.10")[0], judge.NOT_YET)
        self.assertEqual(judge.cm3_load(dict(legacy, xruns=618), "17.10")[0], judge.FAILED)

    def test_missing_modern_control_never_borrows_old_idle_xruns(self):
        import rejudge
        class Other:
            def read_json(self, name, default):
                return {"600_stopped": 100} if name.endswith("xr600.json") else default
        for row, file in (("7.2", "seven-synths"), ("7.4", "buffer-variation-filter")):
            for tagged in ({}, {"proxy_evidence_version": 2}):
                verdict, what = rejudge.cm3(row, file)[2](Other(), dict(self.proxy_out(), xruns=9, window_s=20,
                                                                        **tagged))
                self.assertEqual(verdict, judge.NOT_YET)
                self.assertIn("idle control", what)

    def test_idle_verifies_active_recorders_and_live_releasing_and_cutting_extra_notes(self):
        idle = {"tier": "standard", "slot_seconds": "16", "core_limits_khz": [600000] * 4,
                "running": "0000000", "server_voice_nodes": 0, "record_nodes": 0, "held_notes": 0, "cutting_notes": 0, "tour": "false", "patterns": "false",
                "fading": "false"}
        control = {"before": idle, "after": idle, "window_s": 30, "xruns": 2}
        self.assertEqual(judge.cm3_load(dict(self.proxy_out(), idle_control=control, window_s=20), "7.2")[0],
                         judge.PROXY)
        for broken in ([1], "invalid", 1, True):
            observed = dict(self.proxy_out(), idle_control=broken, window_s=20)
            self.assertEqual(judge.cm3_load(observed, "7.2")[0], judge.NOT_YET)
            self.assertEqual(judge.cm3_load(dict(observed, jack_cpu_max=99), "7.2")[0], judge.FAILED)
        for edge in ("before", "after"):
            for key in ("record_nodes", "held_notes", "cutting_notes"):
                for value in (None, 1):
                    broken = dict(control, **{edge: dict(idle, **{key: value})})
                    verdict, what = judge.cm3_load(dict(self.proxy_out(), idle_control=broken, window_s=20), "7.2")
                    self.assertEqual(verdict, judge.NOT_YET, (edge, key, value, what))

    def test_7_3_validates_applied_sources_and_both_measured_channels(self):
        sizes = [1] * 7
        transitions = [[source, 0.5] for source in (0, 1, 9, 11, 0, 1, 9, 11, 0, 1, 0)]
        levels = {str(v): [{"rms_db": -20, "peak_db": -10}, {"rms_db": -21, "peak_db": -11}]
                  for v in range(1, 8)}
        good = dict(self.proxy_out(), switches_done=True, grain_size_raw=sizes,
                    voice_db={str(v): [-20, -21] for v in range(1, 8)}, solo_channels=levels,
                    source_changes=self.applied_switches()["source_changes"])
        self.assertEqual(judge.cm3_load(good, "7.3")[0], judge.PROXY)
        for changes in (None, [[0, 0.5]], transitions[:-1], [[0, 0.2]] + transitions[1:]):
            bad = dict(good["source_changes"], **{"2": changes})
            self.assertEqual(judge.cm3_load(dict(good, source_changes=bad), "7.3")[0], judge.NOT_YET)
        self.assertEqual(judge.cm3_load(dict(good, solo_channels={}), "7.3")[0], judge.NOT_YET)
        discordant = dict(good["voice_db"], **{"3": [-150, -150]})
        self.assertEqual(judge.cm3_load(dict(good, voice_db=discordant), "7.3")[0], judge.NOT_YET)
        muted = [{"rms_db": -150, "peak_db": -150}] * 2
        self.assertEqual(judge.cm3_load(dict(good, solo_channels=dict(levels, **{"3": muted})), "7.3")[0],
                         judge.FAILED)

    def test_halo_audio_brackets_the_entire_minute_on_both_channels(self):
        # Seconds are relative to starting this recording. Two increasing file
        # sizes bound its start; during/after reads show it still writing.
        capture = {"ready_s": 1, "ready_bytes": [1000, 2000], "cpu_s": [5, 65],
                   "end_bytes": [220000, 230000], "file_bytes": 280044, "frames": [70000, 70000], "rate": 1000}
        self.assertEqual(judge.halo_audio_bounds(capture), ((4000, 65000), (5000, 64000)))
        for broken in (dict(capture, frames=[70000, 64000]), dict(capture, cpu_s=[5, 64]),
                       dict(capture, ready_s=6), dict(capture, end_bytes=[220000, 220000]),
                       dict(capture, ready_bytes=[2000, 2000]), dict(capture, frames=[70000])):
            self.assertIsNone(judge.halo_audio_bounds(broken))

    def test_halo_compares_the_recorded_minute_with_an_interruption_in_its_middle(self):
        capture = {"ready_s": 1, "ready_bytes": [1000, 2000], "cpu_s": [5, 65],
                   "end_bytes": [220000, 230000], "file_bytes": 280044, "frames": [70000, 70000], "rate": 1000}
        signal = sine(75, 70, rate=1000)
        right = signal.copy()
        right[30000:30080] = [0.0] * 80
        for span in judge.halo_audio_bounds(capture):
            heard = section7.listen_frames([signal, right], 1000, span)
            self.assertEqual(heard["zero_runs"], [0, 1])
        self.assertIsNone(judge.halo_audio_bounds(dict(capture, file_bytes=160000)))

    def test_halo_verifies_factory_types_and_both_engine_reader_settings(self):
        voices = [{"source": s, "running": int(i < 3), "voice_synth": int(i == 0), "type": t}
                  for i, (s, t) in enumerate(zip([0, 10, 10, 0, 0, 0, 0], [5, 1, 5, 7, 3, 5, 6]))]
        state = {"name": "halo", "scene": "1", "running": "1110000", "fading": "false", "tour": "false",
                 "engine_voices": voices, "reader_grains": [[0.4, 64], [0.5, 52]]}
        self.assertTrue(judge.halo_playing(state))
        self.assertTrue(judge.halo_playing(dict(state, reader_grains=[[0.40000000596046, 64], [0.5, 52]])))
        for voice in range(3):
            wrong = [dict(v, type=0) if i == voice else v for i, v in enumerate(voices)]
            self.assertFalse(judge.halo_playing(dict(state, engine_voices=wrong)))
        for grains in (None, [[0.4, 1], [0.5, 52]], [[0.4, 64], [0.1, 52]]):
            self.assertFalse(judge.halo_playing(dict(state, reader_grains=grains)))

    def test_7_5_is_not_yet_without_the_midi_half_and_fails_when_the_proxy_did_not_hold(self):
        out = {"tier": "standard", "cpu_limited": True, "take_seconds": "16.0", "patterns_on": "true",
               "flashes": ["seen=0.00:hints:none|0.40:hints:saving_buf_8|0.90:hints:saved_buf_8"],
               "save_polled_done_s": 0.9, "gaps": ["at_s=0.3 max_ms=20.1 wakes=300"],
               "e2_turns_during_save": ["1:8>7", "1:7>6"], "faults": [], "take": self.TAKE_SEEN}
        verdict, what = judge.cm3_save(out)
        self.assertEqual(verdict, "NOT YET")
        self.assertIn("PROXY", what)
        self.assertEqual(judge.cm3_save(dict(out, cpu_limited=False))[0], "FAILED")
        self.assertEqual(judge.cm3_save(dict(out, take_seconds="4.0"))[0], "FAILED")
        self.assertEqual(judge.cm3_save(dict(out, patterns_on="false"))[0], "FAILED")

    def test_7_5_judges_its_own_16_s_take_and_reads_proxy_once_clean_with_the_midi_half(self):
        # #1805: 7.5 asks for a 16 s take, never 3.3's long file; its take's length read or NOT YET
        out = {"console_coverage": observed_consoles(), "tier": "standard", "cpu_limited": True,
               "take_seconds": "16.0", "patterns_on": "true",
               "flashes": ["seen=0.00:hints:none|0.40:hints:saving_buf_8|0.90:hints:saved_buf_8"],
               "save_polled_done_s": 0.9, "gaps": ["at_s=0.3 max_ms=20.1 wakes=300"],
               "e2_turns_during_save": ["1:%d>%d" % (8 - i, 7 - i) for i in range(judge.MIN_SAVE_TURNS)],
               "faults": [], "midi_during_save": {"sent": 10, "answered": 10}, "take": self.TAKE_SEEN}
        verdict, what = judge.cm3_save(out)
        self.assertEqual(verdict, judge.PROXY, what)
        self.assertNotIn("long file", what)
        self.assertIn("a 16.0 s take", what)
        verdict, what = judge.cm3_save({k: v for k, v in out.items() if k != "midi_during_save"})
        self.assertEqual(verdict, judge.NOT_YET, what)
        self.assertNotIn("long file", what)
        for take in (None, "", "nil", "sixteen", [16.0], float("nan")):
            with self.subTest(take=take):
                verdict, what = judge.cm3_save(dict(out, take_seconds=take))
                self.assertEqual(verdict, judge.NOT_YET, what)
                self.assertIn("the take's length not read", what)
        self.assertEqual(judge.cm3_save(dict(out, take_seconds=15.2))[0], judge.FAILED)
        self.assertEqual(judge.cm3_save(dict(out, take_seconds=15.6))[0], judge.PROXY)
        self.assertEqual(judge.cm3_save(dict(out, midi_during_save={"sent": 10, "answered": 9}))[0], judge.FAILED)
        # 3.3 still owes its long file
        self.assertIn("the slot's length not read", judge.long_save(out, slot=8)[1])

    # 7.5's take as save_take observes it (#2033): slot 8 before the press, then the take's own engine reports
    TAKE_SEEN = {"before": {"status": "loaded", "seconds": "16.0"}, "number": 4, "states": ["recording", "ended"],
                 "answered": 70, "answered_after_end": 0}

    def test_7_5_s_expected_end_is_a_logged_threshold_the_step_uses(self):
        # #2033 follow-up: the end decides FAILED against NOT YET, so it is a judge threshold the log pins
        self.assertIn("TAKE_END_S", all_thresholds())
        self.assertEqual(judge.TAKE_END_S, 24.0)
        self.assertFalse(hasattr(section7, "SAVE_TAKE_END_S"))
        # the bound it must clear: the take, its stop fade, the press behind the gate's largest burst, one poll
        # period and its reply limit (section17.SESSION_TAKE_POLL_S each)
        import section17
        bound = judge.TAKE_S + 0.005 + 0.32 + 2 * section17.SESSION_TAKE_POLL_S
        self.assertGreater(judge.TAKE_END_S, bound)
        self.assertLess(judge.TAKE_END_S, section7.SAVE_TAKE_WAIT_S)

    def test_7_5_judges_only_a_take_it_saw_recorded_never_the_slot_s_earlier_audio(self):
        # #2033: a slot 8 that already held the long file's 16 s satisfied the step's poll with no take recorded
        out = {"console_coverage": observed_consoles(), "tier": "standard", "cpu_limited": True,
               "take_seconds": "16.0", "patterns_on": "true",
               "flashes": ["seen=0.00:hints:none|0.40:hints:saving_buf_8|0.90:hints:saved_buf_8"],
               "save_polled_done_s": 0.9, "gaps": ["at_s=0.3 max_ms=20.1 wakes=300"],
               "e2_turns_during_save": ["1:%d>%d" % (8 - i, 7 - i) for i in range(judge.MIN_SAVE_TURNS)],
               "faults": [], "midi_during_save": {"sent": 10, "answered": 10}}
        seen = self.TAKE_SEEN
        self.assertEqual(judge.cm3_save(dict(out, take=seen))[0], judge.PROXY)
        # a clean save of a slot never seen recording: the observation missing or unread is NOT YET
        for take in (None, {}, dict(seen, before=None), dict(seen, number=None), dict(seen, number=0),
                     dict(seen, states=None), dict(seen, answered=None), dict(seen, states=[], answered=0),
                     dict(seen, states=["armed", "recording"]), dict(seen, answered_after_end=None),
                     # round 1: answered reads all before the take could have ended prove nothing (a slow
                     # REPL can answer only early); armed for the number is a report, not "never recorded"
                     dict(seen, states=[], answered=3), dict(seen, states=["armed"], answered_after_end=5)):
            with self.subTest(take=take):
                verdict, what = judge.cm3_save(dict(out, take=take) if take is not None else out)
                self.assertEqual(verdict, judge.NOT_YET, what)
                self.assertIn("rerun `step save_take`", what)
        # canceled, or an answered read after the take's expected end with no report for its number: FAILED
        for take in (dict(seen, states=[], answered_after_end=2), dict(seen, states=["recording", "canceled"]),
                     dict(seen, states=["armed", "canceled"]), dict(seen, states=["canceled"])):
            with self.subTest(take=take):
                verdict, what = judge.cm3_save(dict(out, take=take))
                self.assertEqual(verdict, judge.FAILED, what)
                self.assertIn("slot 8 never recorded the take", what)
        # round 1: the take's own `ended` shows it recorded, whether or not its `recording` was seen
        for states in (["ended"], ["armed", "ended"]):
            with self.subTest(states=states):
                verdict, what = judge.cm3_save(dict(out, take=dict(seen, states=states)))
                self.assertEqual(verdict, judge.PROXY, what)
        verdict, what = judge.cm3_save(dict(out, take=dict(seen, states=["armed", "recording", "ended"])))
        self.assertEqual(verdict, judge.PROXY, what)
        self.assertIn("loaded with 16.0 s before the press", what)

    def test_save_take_reads_slot_8_before_its_press_and_records_the_take_s_own_engine_reports(self):
        # #2033: what the step reads on the device, in order; nothing is cleared, deleted or restarted for it
        from unittest.mock import Mock, patch

        class Clock:
            now = 0

            def monotonic(self):
                return self.now

            def sleep(self, seconds):
                self.now += seconds

        for reports, states, verdict in ((["0", "-143", "-143", "-151"], ["recording", "ended"], judge.NOT_YET),
                                         (["0"], [], judge.FAILED),
                                         # round 1: sclang answered only early, then no reply: not observed
                                         (["0", "0", "lost"], [], judge.NOT_YET)):
            with self.subTest(states=states), tempfile.TemporaryDirectory() as folder:
                calls = []
                console = os.path.join(folder, "matron.txt")
                with open(console, "w", encoding="utf-8") as handle:
                    handle.write("rig: gaps at_s=0.3 max_ms=20.1 wakes=300\n"
                                 "rig: flashes seen=0.00:hints:none|0.40:hints:saving_buf_8|0.90:hints:saved_buf_8\n")
                answers = iter(reports)

                def lua_value(expression):
                    calls.append(("lua_value", expression))
                    if "records_sent" in expression:
                        return "3"
                    if "buffers.status(8)" in expression:
                        return "loaded"
                    if "buffers[8].seconds" in expression:
                        return "16.0"
                    if "pending_saves" in expression:
                        return "0"
                    return "true"

                def sc_value(expression, wait):
                    calls.append(("sc_value", expression))
                    answer = next(answers, reports[-1])
                    if answer == "lost":
                        raise section7.norns.RigError("no reply in time")
                    return answer

                rig = Mock()
                rig.status.return_value = {"tier": "standard"}
                rig.device.lua_value.side_effect = lua_value
                rig.device.sc_value.side_effect = sc_value
                rig.device.lua.return_value = "rig-turns 1:8>7"
                rig.report.side_effect = lambda text, kind: calls.append(("report", text))
                rig.quiet.return_value = ([console], [])
                with patch.object(section7, "limit_cpus", return_value=True), \
                        patch.object(section7, "cpus_limited", return_value=True), \
                        patch.object(section7.norns, "require_window"), \
                        patch.object(section7.section3, "saved_paths_before", return_value=set()), \
                        patch.object(section7.section3, "remove_new_saves", return_value=[]), \
                        patch.object(section7.time, "sleep"), patch.object(section17, "time", Clock()):
                    self.assertEqual(section7.save_take(rig), 0)
                (section, name, out), _ = rig.save_json.call_args
                self.assertEqual((section, name), ("7", "save-take"))
                take = out["take"]
                self.assertEqual(take["before"], {"status": "loaded", "seconds": "16.0"})
                self.assertEqual((take["number"], take["states"]), (4, states))
                self.assertGreater(take["answered"], 0)
                # reads answered after the take's expected end, only when it never ended before them
                self.assertEqual(take["answered_after_end"] > 0, not states and reports[-1] == "0")
                press = calls.index(("report", "rig.press(3); rig.status()"))
                before = [c for c in calls[:press] if c[0] == "lua_value"]
                self.assertTrue(any("buffers.status(8)" in c[1] for c in before), before)
                self.assertTrue(any("records_sent" in c[1] for c in before), before)
                self.assertFalse(any(c[0] == "sc_value" for c in calls[:press]))
                self.assertFalse(any("clear_buffer" in c[1] for c in calls if c[0] == "report"))
                self.assertEqual(rig.verdict.call_args[0][1], verdict)  # no MIDI half: at best NOT YET

    def karplus_out(self):
        reading = {"loudest": {"start_s": 3.1, "rms_db": -20.0, "peak_db": -12.0}, "rms_1s_db": -22.0, "peak_db": -12.0}
        quiet = dict(reading, loudest={"start_s": 6.4, "rms_db": -31.5, "peak_db": -20.0}, peak_db=-20.0)
        return {"pitches_hz": [110, 330, 990], "readings": {
            kind: {str(p): (quiet if kind == "karplus" else reading) for p in (110, 330, 990)}
            for kind in ("karplus", "wave", "fm")}}

    def test_1350_gives_the_karplus_voice_s_level_against_wave_and_fm_at_each_pitch(self):
        verdict, what = judge.karplus_level(self.karplus_out())
        self.assertEqual(verdict, "PROXY")
        self.assertIn("110 Hz: karplus -31.5 dB in its loudest 300 ms, 11.5 dB under wave, 11.5 dB under fm", what)
        self.assertIn("by peak 8.0 dB under wave", what)

    def test_1350_fails_on_a_silent_reading(self):
        out = self.karplus_out()
        out["readings"]["fm"]["330"] = {"loudest": None, "rms_1s_db": None, "peak_db": -150.0}
        self.assertEqual(judge.karplus_level(out)[0], "FAILED")

    def load_steps_out(self, quiet, trials):
        # trials: [{step: xruns}], each step about as long as the others
        return {"quiet_30s": quiet, "trials": [[{"step": step, "seconds": 0.5, "state": "done", "xruns": xruns}
                                                for step, xruns in trial.items()] for trial in trials]}

    def test_1388_s_table_charges_a_step_its_xruns_over_its_own_trial_s_median(self):
        full = self.load_steps_out(0, [{"read": 2, "zero": 0, "busy": 0}, {"read": 2, "zero": 0, "busy": 0},
                                       {"read": 3, "zero": 0, "busy": 1}])
        # 600 MHz: the background swings from trial to trial (the one quiet
        # reading before the trials says nothing of each trial's rate)
        slow = self.load_steps_out(60, [{"read": 40, "zero": 36, "busy": 35}, {"read": 300, "zero": 330, "busy": 320},
                                        {"read": 12, "zero": 8, "busy": 9}])
        table = judge.load_steps({"16 s, full speed": full, "16 s, 600 MHz": slow})
        self.assertEqual(table["cells"]["read"]["16 s, full speed"], {"xruns": [2, 2, 3], "excess": [2, 2, 2]})
        self.assertEqual(table["cells"]["read"]["16 s, 600 MHz"], {"xruns": [40, 300, 12], "excess": [4, -20, 3]})
        # a step costs where its median excess reaches 2 and half its trials' median
        self.assertEqual(table["costly"], {"read": ["16 s, full speed"]})
        self.assertIn("| read | 2, 2, 3 (+2, +2, +2) | 40, 300, 12 (+4, -20, +3) |", table["text"])
        self.assertIn("| trial medians | 0, 0, 1 | 36, 320, 9 |", table["text"])

    def test_the_load_steps_probe_is_proven_failing_on_a_missing_snapshot_and_a_missing_file(self):
        proof = {"no_decode": {"read": "failed"}, "missing_file": {"decode": "done", "read": "failed"},
                 "whole": {"decode": "done", "read": "done"}}
        proved, text = judge.load_steps_proof(proof)
        self.assertTrue(proved, text)
        for case, step, state in (("no_decode", "read", "done"), ("missing_file", "read", "done"),
                                  ("whole", "read", "failed"), ("missing_file", "decode", "failed")):
            broken = json.loads(json.dumps(proof))
            broken[case][step] = state
            self.assertFalse(judge.load_steps_proof(broken)[0], (case, step, state))
        self.assertFalse(judge.load_steps_proof(None)[0])

    def test_a_failed_load_step_is_marked_in_the_table_and_never_read_as_cheap(self):
        # #1408: a read of a missing file answered /fail and read \done: its
        # row must say it failed, and its xruns stand for nothing
        out = self.load_steps_out(0, [{"read": 0, "zero": 0, "busy": 0}] * 3)
        out["trials"][0][0]["state"] = "failed"
        out["trials"][1][0]["state"] = "skipped"
        table = judge.load_steps({"16 s, full speed": out})
        self.assertEqual(table["cells"]["read"]["16 s, full speed"]["xruns"], [0])
        self.assertEqual(table["cells"]["read"]["16 s, full speed"]["not_done"], ["failed", "skipped"])
        self.assertIn("1 failed", table["text"])

    FIXED = "085a86bbb132eb571a1d8d0a02e8b9930fdb6006"

    def load_gaps(self, seconds, xruns=None, gaps=None, proof=0.501, commit=FIXED,
                  decodes=(0.077, 0.078, 0.076), shams=None, limited=False, file=None):
        # by default as many loads and shams as a pass needs (judge.MIN_LOADS_1388)
        enough = judge.MIN_LOADS_1388
        xruns = (0,) * enough if xruns is None else xruns
        gaps = ((0.090, 0.095, 0.085) * enough)[:len(xruns)] if gaps is None else gaps
        shams = (0,) * enough if shams is None else shams
        out = {"slot_seconds": seconds, "tier": "standard" if limited else "high", "commit": commit,
               "model": "Raspberry Pi 4 Model B", "hardware_max_khz": [1500000] * 4,
               "core_limits_khz": [600000 if limited else 1500000] * 4,
               "cpu_limited": limited, "proof": {"stall_s": 0.5, "gap_s": proof},
               "quiet": {"seconds": 20, "xruns": 0, "gap_s": 0.008}, "decodes_s": list(decodes),
               "trials": [{"load_s": 2.0, "xruns": x, "gap_s": g} for x, g in zip(xruns, gaps)],
               "shams": [{"xruns": x} for x in shams]}
        if file:
            out["file"] = file
        return out

    def test_1684_unknown_run_entry_preserves_a_pending_citation_during_filtered_replay(self):
        import rejudge
        for unknown in (None, "unrecorded"):
            with self.subTest(unknown=unknown), tempfile.TemporaryDirectory() as folder:
                _, rig = Bookkeeping().rig(folder)
                name = "load-gaps-high-60s-" + self.FIXED[:8]
                path = "1388/" + name + ".json"
                rig.save_json("1388", name, dict(self.load_gaps(60), engine_broken=None))
                rig.write_json_atomic("runs.json", {path: unknown})
                row = {"at": "2026-11-28 18:00:24", "what": "10 xruns at a load", "evidence": path}
                rig.write_json_atomic("recurrences.json", {"#1388": [row]})
                rejudge.rejudge(rig, only=["#1391"])
                self.assertEqual(rig.read_json("recurrences.json", {}), {"#1388": [row]})

    def test_1684_replay_checks_the_selected_load_capture_start(self):
        import rejudge
        cases = (
            # The recorded run date means start for the newer load-gaps format.
            ("earlier", "2026-11-28 17:55", "current", False, True),
            ("same minute", "2026-11-28 18:00", "current", False, True),
            ("later", "2026-12-02 09:00", "current", False, False),
            ("rotated later", "2026-12-02 09:00", "current", True, False),
            ("rotated earlier", "2026-11-28 17:55", "current", True, True),
            # These formats instead saved the current clock after all trials.
            ("old gaps writer", "2026-11-28 18:03", "old gaps", True, True),
            ("xrun writer", "2026-11-28 18:03", "xruns", False, True),
            ("missing archived run", None, "current", True, True),
        )
        for label, date, form, rotate, held in cases:
            with self.subTest(label=label), tempfile.TemporaryDirectory() as folder:
                _, rig = Bookkeeping().rig(folder)
                name = "load-gaps-high-60s-" + self.FIXED[:8]
                counts = (0, 10 if held else 0, 0)
                data = self.load_gaps(60, xruns=counts)
                if form == "current":
                    data["engine_broken"] = None
                elif form == "xruns":
                    name = "load-xruns-high-60s-full"
                    data = {"trials": [{"xruns_load": n} for n in counts]}
                original = "1388/" + name + ".json"
                saved = rig.save_json("1388", name, data, run={"date": date, "commit": self.FIXED})
                target = original
                if rotate:
                    closed = time.mktime(time.strptime((date or "2026-11-28")[:10] + " 18:04:00",
                                                       "%Y-%m-%d %H:%M:%S"))
                    os.utime(saved, (closed, closed))
                    rig.save_json("1388", name, self.load_gaps(60, xruns=(0, 0, 0)),
                                  run={"date": "2026-12-03 09:00", "commit": self.FIXED})
                    target = "1388/%s-%s.json" % (name, time.strftime("%Y%m%d-%H%M%S", time.localtime(closed)))
                    if date is None:
                        index = rig.read_json("runs.json", {})
                        del index[target]
                        rig.write_json_atomic("runs.json", index)
                sibling = "1388/console.json"
                rig.save_json("1388", "console", {"fault": True},
                              run={"date": "2026-11-28 17:55", "commit": self.FIXED})
                observation = {"at": "2026-11-28 18:00:24", "what": "10 xruns at a load",
                               "evidence": original + ", " + sibling}
                rig.write_json_atomic("recurrences.json", {"#1388": [observation]})
                rejudge.rejudge(rig, only=["#1388"])
                row, = rig.read_json("recurrences.json", {})["#1388"]
                self.assertEqual(row["what"], "10 xruns at a load")
                self.assertEqual(row["evidence"], target + ", " + sibling if held else sibling)
                self.assertEqual(row.get("unresolved_evidence", []), [] if held else [original])
                if held:
                    key = "xruns_load" if form == "xruns" else "xruns"
                    self.assertEqual([t[key] for t in rig.read_json(target, {})["trials"]], [0, 10, 0])

    def proxy(self, **change):
        return self.load_gaps(16, **dict({"xruns": (40, 39, 40), "shams": (38, 41, 37), "limited": True}, **change))

    def test_1388_passes_with_no_xrun_at_a_16_s_and_a_60_s_load_and_the_proxy_s_figure_given(self):
        verdict, what = judge.load_xruns_1388([self.load_gaps(16), self.load_gaps(60), self.proxy()])
        self.assertEqual(verdict, judge.PASSED, what)
        self.assertIn("CM3 proxy", what)
        self.assertIn("119 xruns at 3 loads", what)  # the proxy's figure, told and not judged
        self.assertEqual(judge.load_xruns_1388([self.load_gaps(16), self.load_gaps(60, xruns=(0, 1, 0)),
                                                self.proxy()])[0], judge.FAILED)
        self.assertEqual(judge.load_xruns_1388([self.load_gaps(16), self.proxy()])[0], judge.NOT_YET)  # no 60 s run
        # the shams (every call of a load trial but the load) are the background: an xrun they match is not the load's
        rest = (0,) * (judge.MIN_LOADS_1388 - 2)
        background = [self.load_gaps(16), self.load_gaps(60, xruns=(0, 1) + rest, shams=(1, 0) + rest), self.proxy()]
        verdict, what = judge.load_xruns_1388(background)
        self.assertEqual(verdict, judge.PASSED, what)
        self.assertIn("shams", what)
        self.assertEqual(judge.load_xruns_1388([self.load_gaps(16), self.load_gaps(60, xruns=(1, 1, 0), shams=(1, 0, 0)),
                                                self.proxy()])[0], judge.FAILED)
        unshammed = self.load_gaps(60)
        del unshammed["shams"]
        self.assertEqual(judge.load_xruns_1388([self.load_gaps(16), unshammed, self.proxy()])[0],
                         judge.NOT_YET)  # no background
        # a run of the commit before the fix is the contrast, never the verdict
        before = self.load_gaps(60, xruns=(2, 2, 3), commit="70464358")
        verdict, what = judge.load_xruns_1388([self.load_gaps(16), before, self.proxy()])
        self.assertEqual(verdict, judge.NOT_YET)
        self.assertIn("before the fix (70464358)", what)

    def test_1388_s_minimum_loads_rule_out_an_xrun_at_one_load_in_ten_at_95_percent(self):
        import math
        rate, confidence = judge.LOAD_RATE_RULED_OUT, judge.RULE_OUT_CONFIDENCE
        self.assertEqual((rate, confidence), (0.1, 0.95))
        # with none of n loads xrunning, a rate p is ruled out when (1 - p) ** n <= 1 - confidence
        self.assertEqual(judge.MIN_LOADS_1388, math.ceil(math.log(1 - confidence) / math.log(1 - rate)))
        self.assertEqual(judge.MIN_LOADS_1388, 29)
        for name in ("LOAD_RATE_RULED_OUT", "RULE_OUT_CONFIDENCE", "MIN_LOADS_1388"):
            self.assertIn(name, pinned_thresholds())
        self.assertAlmostEqual(judge.ruled_out_rate(29), 0.098, places=3)

    def test_1388_and_1404_below_the_minimum_loads_are_not_yet_and_say_how_many_are_held_and_needed(self):
        short = judge.MIN_LOADS_1388 - 1
        few = [self.load_gaps(16, xruns=(0,) * short, shams=(0,) * short), self.load_gaps(60), self.load_gaps(300),
               self.proxy()]
        for rule in (judge.load_xruns_1388, judge.load_gap_1404):
            verdict, what = rule(few)
            self.assertEqual(verdict, judge.NOT_YET, (rule.__name__, what))
            self.assertIn("%d loads held, %d needed" % (short, judge.MIN_LOADS_1388), what)
        # three runs of three loads (out2's 10 and 11 included) are short of a pass
        three = [self.load_gaps(n, xruns=(0, 0, 0), shams=(0, 0, 0)) for n in (16, 60, 300)] + [self.proxy()]
        self.assertEqual(judge.load_xruns_1388(three)[0], judge.NOT_YET)
        self.assertEqual(judge.load_gap_1404(three)[0], judge.NOT_YET)
        # a failure needs only what shows it
        self.assertEqual(judge.load_xruns_1388([self.load_gaps(16, xruns=(0, 1, 0), shams=(0, 0, 0)),
                                                self.load_gaps(60), self.proxy()])[0], judge.FAILED)
        self.assertEqual(judge.load_gap_1404([self.load_gaps(16, xruns=(0,), gaps=(0.5,)), self.load_gaps(60),
                                              self.load_gaps(300)])[0], judge.FAILED)
        # at the minimum, a pass, telling what it rules out
        verdict, what = judge.load_xruns_1388([self.load_gaps(16), self.load_gaps(60), self.proxy()])
        self.assertEqual(verdict, judge.PASSED, what)
        self.assertIn("rule out an xrun at more than 9.8 % of loads at 95 %", what)

    def test_xrun_rate_bound_is_only_reported_for_a_clean_length(self):
        n = judge.MIN_LOADS_1388
        verdict, text = judge.load_xruns_1388([self.load_gaps(16, xruns=[1] * n, shams=[1] * n),
                                              self.load_gaps(60), self.proxy()])
        self.assertEqual(verdict, judge.PASSED, text)
        self.assertIn("%d xruns at %d loads" % (n, n), text)
        self.assertEqual(text.count("rule out an xrun"), 1)

    def test_gap_rate_bound_is_only_reported_for_a_clean_length(self):
        n = judge.MIN_LOADS_1388
        verdict, text = judge.load_gap_1404([self.load_gaps(16, gaps=[0.5] * n), self.load_gaps(60),
                                            self.load_gaps(300)])
        self.assertEqual(verdict, judge.FAILED, text)
        self.assertNotIn("16 s: %d loads judged rule out" % n, text)
        self.assertEqual(text.count("rule out a gap"), 2)

    def test_proxy_requires_the_measured_standard_tier_16_second_run(self):
        full = [self.load_gaps(16), self.load_gaps(60)]
        for seconds, tier, limited in ((300, "high", True), (16, "high", True),
                                       (60, "standard", True), (16, None, True),
                                       (16, "standard", "false")):
            wrong = dict(self.load_gaps(seconds, limited=True), tier=tier, cpu_limited=limited)
            with self.subTest(seconds=seconds, tier=tier, limited=limited):
                self.assertEqual(judge.load_xruns_1388(full + [wrong])[0], judge.NOT_YET)
                verdict, text = judge.load_xruns_1388(full + [wrong, self.proxy()])
                self.assertEqual(verdict, judge.PASSED, text)
                self.assertIn("119 xruns at 3 loads", text)

    def test_load_cpu_measurement_requires_all_pi4_cores_at_the_reported_clock(self):
        from unittest.mock import Mock
        full = [self.load_gaps(16), self.load_gaps(60)]
        for limits, qualifies in (([600000] * 4, True), ([600000], False), ([300000] * 4, False),
                                  ([600000] * 3 + [1500000], False), ([], False)):
            device = Mock()
            device.ssh.side_effect = ["Raspberry Pi 4 Model B Rev 1.4",
                                      "\n".join("performance %d" % cap for cap in limits),
                                      "1500000\n" * 4 + "--modules--\n"]
            readings = section1388.load_cpu_readings(Mock(device=device))
            with self.subTest(limits=limits):
                self.assertEqual(readings["core_limits_khz"], limits)
                sample = dict(self.proxy(), **readings)
                self.assertEqual(judge.load_xruns_1388(full + [sample])[0],
                                 judge.PASSED if qualifies else judge.NOT_YET)
                if not limits:
                    sample.update(cpu_limited=False, tier="high")
                    self.assertEqual(judge.load_xruns_1388(full + [self.proxy(), sample])[0], judge.PASSED)
        wrong_model = dict(self.proxy(), model="Raspberry Pi 3")
        self.assertEqual(judge.load_xruns_1388(full + [wrong_model])[0], judge.NOT_YET)

    def test_legacy_clock_flag_keeps_readings_without_proving_a_hardware_condition(self):
        full = [self.load_gaps(16), self.load_gaps(60)]
        old_proxy = self.proxy()
        old_full = self.load_gaps(16)
        for run in (old_full, old_proxy):
            for key in ("core_limits_khz", "hardware_max_khz", "model"):
                run.pop(key, None)
        self.assertEqual(judge.load_xruns_1388(full + [old_proxy])[0], judge.NOT_YET)
        self.assertEqual(judge.load_xruns_1388([old_full, full[1], self.proxy()])[0], judge.NOT_YET)
        old_full["trials"][0]["xruns"] = 3
        verdict, text = judge.load_xruns_1388([old_full, full[1], self.proxy()])
        self.assertEqual(verdict, judge.FAILED, text)
        self.assertIn("3 xruns", text)

    def test_legacy_gap_readings_preserve_failures_without_qualifying_clean_rates(self):
        runs = [self.load_gaps(n) for n in (16, 60, 300)]
        for run in runs:
            for key in ("core_limits_khz", "hardware_max_khz", "model"):
                del run[key]
        verdict, text = judge.load_gap_1404(runs)
        self.assertEqual(verdict, judge.NOT_YET, text)
        self.assertNotIn("rule out", text)
        runs[1]["trials"][0]["gap_s"] = 2.5
        verdict, text = judge.load_gap_1404(runs)
        self.assertEqual(verdict, judge.FAILED, text)
        self.assertIn("2500 ms", text)
        self.assertNotIn("rule out", text)

    def test_load_rule_changes_have_proofs_in_the_parsed_log(self):
        for issue in ("#1580", "#1581"):
            self.assertTrue(any(issue in row["reason"] and row["proof"] for row in read_rule_log()), issue)

    def test_1388_without_the_cm3_proxy_s_figure_is_not_yet_and_says_so(self):
        verdict, what = judge.load_xruns_1388([self.load_gaps(16), self.load_gaps(60)])
        self.assertEqual(verdict, judge.NOT_YET, what)
        self.assertIn("the CM3 proxy's figure not given", what)
        # a proxy run at another commit gives no figure either
        verdict, what = judge.load_xruns_1388([self.load_gaps(16), self.load_gaps(60), self.proxy(commit="2bb38fc4")])
        self.assertEqual(verdict, judge.NOT_YET, what)

    def test_1388_pools_every_run_of_the_fixed_commit_and_names_the_file_holding_an_xrun(self):
        earlier = self.load_gaps(60, xruns=(0, 1, 0), file="1388/load-gaps-high-60s-085a86bb-20261202-160626.json")
        del earlier["shams"]  # the first runs had no shams
        later = self.load_gaps(60, xruns=(0,) * 8, gaps=(0.016,) * 8, shams=(0,) * 8,
                               file="1388/load-gaps-high-60s-085a86bb.json")
        verdict, what = judge.load_xruns_1388([self.load_gaps(16), earlier, later, self.proxy()])
        self.assertEqual(verdict, judge.FAILED, what)
        self.assertIn("1 xrun at 11 loads", what)
        self.assertIn("0 at 8 shams", what)
        self.assertIn("1 at 1388/load-gaps-high-60s-085a86bb-20261202-160626.json", what)
        # order never matters: the later file first reads the same
        self.assertEqual(judge.load_xruns_1388([later, self.proxy(), earlier, self.load_gaps(16)])[0], judge.FAILED)
        # a run of another commit sorting after the fixed one never replaces it
        other = self.load_gaps(60, xruns=(0, 0, 0), commit="2bb38fc4")
        self.assertEqual(judge.load_xruns_1388([self.load_gaps(16), earlier, later, other, self.proxy()])[0],
                         judge.FAILED)

    def test_1388_counts_only_runs_of_a_commit_known_to_hold_the_fix(self):
        for commit in ("2bb38fc4", None, ""):
            runs = [self.load_gaps(16, commit=commit), self.load_gaps(60, commit=commit), self.proxy(commit=commit)]
            verdict, what = judge.load_xruns_1388(runs)
            self.assertEqual(verdict, judge.NOT_YET, (commit, what))
            self.assertIn("not counted", what)
        verdict, what = judge.load_xruns_1388([self.load_gaps(16, commit="2bb38fc4"), self.load_gaps(60, commit=None)])
        self.assertIn("2bb38fc4", what)
        self.assertIn("commit not recorded", what)
        # a fixed set complete beside a run the rig cannot place: not a pass while that run is unplaced
        verdict, what = judge.load_xruns_1388([self.load_gaps(16), self.load_gaps(60), self.proxy(),
                                               self.load_gaps(60, commit="2bb38fc4")])
        self.assertEqual(verdict, judge.NOT_YET, what)
        # every known commit, by its whole hash or its first eight characters
        for known in judge.FIX_1388_COMMITS:
            runs = [self.load_gaps(16, commit=known[:8]), self.load_gaps(60, commit=known), self.proxy(commit=known)]
            self.assertEqual(judge.load_xruns_1388(runs)[0], judge.PASSED)
        self.assertFalse(hasattr(judge, "FIX_1388_COMMIT"))  # the one commit no judge read

    def test_1388_and_1404_with_no_trials_are_not_yet_never_passed_or_a_crash(self):
        empty = [self.load_gaps(n, xruns=(), gaps=(), shams=()) for n in (16, 60, 300)] + [
            self.proxy(xruns=(), gaps=(), shams=())]
        verdict, what = judge.load_xruns_1388(empty)
        self.assertEqual(verdict, judge.NOT_YET, what)
        self.assertIn("no load", what)
        verdict, what = judge.load_gap_1404(empty)
        self.assertEqual(verdict, judge.NOT_YET, what)
        self.assertIn("no load", what)
        self.assertEqual(judge.load_xruns_1388([])[0], judge.NOT_YET)
        self.assertEqual(judge.load_gap_1404([])[0], judge.NOT_YET)

    def test_1404_counts_only_runs_of_a_commit_known_to_hold_the_fix_and_pools_them(self):
        runs = [self.load_gaps(n, commit="2bb38fc4") for n in (16, 60, 300)]
        verdict, what = judge.load_gap_1404(runs)
        self.assertEqual(verdict, judge.NOT_YET, what)
        self.assertIn("not counted", what)
        # an earlier fixed run's long gap is judged, whichever file sorts last
        bound = judge.LOAD_GAP_DECODES * 0.077 + judge.LOAD_GAP_SLACK_S
        late = self.load_gaps(60, gaps=(0.01, bound + 0.01, 0.01))
        self.assertEqual(judge.load_gap_1404([self.load_gaps(16), late, self.load_gaps(60), self.load_gaps(300)])[0],
                         judge.FAILED)

    def test_1404_bounds_sclang_s_largest_gap_at_each_load_once_its_measure_saw_a_stall(self):
        runs = [self.load_gaps(16), self.load_gaps(60), self.load_gaps(300)]
        verdict, what = judge.load_gap_1404(runs)
        self.assertEqual(verdict, judge.PASSED, what)
        # the engine check's own rule: under LOAD_GAP_DECODES times the decode alone, timed on the device, and the slack
        bound = judge.LOAD_GAP_DECODES * 0.077 + judge.LOAD_GAP_SLACK_S
        late = [self.load_gaps(16), self.load_gaps(60, gaps=(0.01, bound + 0.002, 0.01)), self.load_gaps(300)]
        self.assertEqual(judge.load_gap_1404(late)[0], judge.FAILED)
        near = [self.load_gaps(16), self.load_gaps(60, gaps=(0.01, bound - 0.002) + (0.01,) * (judge.MIN_LOADS_1388 - 2)),
                self.load_gaps(300)]
        self.assertEqual(judge.load_gap_1404(near)[0], judge.PASSED)
        # a writeback's stall (#1404 before its fix, 0.3 s and more) fails whatever the decode
        self.assertEqual(judge.load_gap_1404([self.load_gaps(16, gaps=(0.3, 0.09, 0.09)), self.load_gaps(60),
                                              self.load_gaps(300)])[0], judge.FAILED)
        undecoded = [self.load_gaps(16, decodes=()), self.load_gaps(60), self.load_gaps(300)]
        self.assertEqual(judge.load_gap_1404(undecoded)[0], judge.NOT_YET)  # no decode timed: no bound
        blind = [self.load_gaps(16, proof=0.05), self.load_gaps(60), self.load_gaps(300)]
        self.assertEqual(judge.load_gap_1404(blind)[0], judge.NOT_YET)  # the ticker missed a 0.5 s stall
        self.assertEqual(judge.load_gap_1404(runs[:2])[0], judge.NOT_YET)  # no 300 s load

    def test_the_load_steps_probe_reads_only_files_it_found_and_fails_on_a_server_failure(self):
        with open(os.path.join(HERE, "load-steps.scd"), encoding="utf-8") as handle:
            text = handle.read()
        self.assertNotIn("snapshot.path", text)  # the snapshot's name, no file (#1408)
        # as loadSlot: the lesser of the file and the slot, or a slot longer than the file reads a shortfall
        frames_line = next(line for line in text.splitlines() if line.startswith("~loadSteps[\\frames] ="))
        self.assertIn("numFrames", frames_line)
        self.assertIn(".min(", frames_line)
        steps = text[text.index("~loadSteps[\\steps] = ("):text.index("~loadSteps[\\run]")]
        bodies = re.split(r"\n    (\w+): \{", steps)
        named = dict(zip(bodies[1::2], bodies[2::2]))
        # Charge the frame count chosen for the decode, including any interleaved stage.
        self.assertRegex(named["decode"], r"openLoadSnapshot\([^;]+,\s*atOnce,\s*frames\)")
        for step in ("read", "readL", "readChannel"):
            self.assertIn("~loadSteps[\\needFiles]", named[step], step)
            self.assertIn("~loadSteps[\\serverReads]", named[step], step)
        self.assertIn("splitLoadSnapshot", named["split"])
        self.assertEqual(section1388.ORDER.count("split"), 1)
        self.assertNotIn("RIG_SCRATCH", text)  # scratchDir is the engine's public getter

    def test_sclang_s_socket_buffer_is_read_from_ss(self):
        text = ("UNCONN 0 0 0.0.0.0:57120 0.0.0.0:* users:((\"sclang\",pid=2783,fd=9))\n"
                "\t skmem:(r0,rb212992,t0,tb212992,f4096,w0,o0,bl0,d3102)\n")
        self.assertEqual(section1388.socket_buffer(text), {"rb": 212992, "drops": 3102})
        self.assertIsNone(section1388.socket_buffer("nothing"))

    def test_input_proof_restores_a_finite_or_muted_softcut_level(self):
        import subprocess
        import technique3
        from unittest.mock import Mock

        for level, expected in (("-12.5", "-12.5"), ("-inf", "-math.huge")):
            with self.subTest(level=level):
                rig = Mock()
                rig.device.lua.return_value, rig.device.lua_value.return_value = "rig-softcut off\n", level
                technique3.stop(rig, level)
                command = rig.device.lua.call_args.args[0]
                program = (
                    'softcut = {play=function(v,x) io.write("play",v,"=",x," ") end, '
                    'enable=function(v,x) io.write("enable",v,"=",x," ") end, '
                    'buffer_clear=function() io.write("clear ") end}; '
                    'params = {set=function(self,id,x) assert(id=="softcut_level" and x==%s) end}; ' % expected
                ) + command
                lua = shutil.which("lua") or shutil.which("luajit")
                if not lua:
                    self.skipTest("no lua on PATH")
                run = subprocess.run([lua, "-"], input=program, text=True, stdout=subprocess.PIPE,
                                     stderr=subprocess.STDOUT, timeout=10)
                self.assertEqual(run.returncode, 0, run.stdout)
                self.assertEqual(run.stdout.strip(), "play5=0 enable5=0 play6=0 enable6=0 clear rig-softcut off")
                self.assertEqual(rig.device.lua.call_args.kwargs["until"], "rig-softcut off")

    def test_technique_3_s_softcut_setup_loops_voices_5_and_6_panned_apart(self):
        import technique3
        text = technique3.softcut_setup(20)
        for part in ("softcut.pan(5, -1)", "softcut.pan(6, 1)", "softcut.buffer(6, 2)", "softcut.loop_end(5, 20)",
                     "softcut.rec(6, 0)", "softcut.play(6, 1)"):
            self.assertIn(part, text)

    def test_technique_3_is_proved_when_the_tone_comes_only_with_the_cable(self):
        silent = {"silent": True, "freq_hz": None, "rms_db": -150.0}
        tone = {"silent": False, "freq_hz": 440.6, "rms_db": -24.0}
        proved, what = judge.technique3({"before": silent, "cabled": tone, "after": silent})
        self.assertTrue(proved)
        self.assertIn("440.6 Hz", what)
        self.assertFalse(judge.technique3({"before": tone, "cabled": tone, "after": silent})[0])
        self.assertFalse(judge.technique3({"before": silent, "cabled": dict(tone, freq_hz=480.0),
                                           "after": silent})[0])
        self.assertFalse(judge.technique3({"before": silent, "cabled": silent, "after": silent})[0])

    def test_each_pluck_s_window_is_found_one_per_pluck(self):
        burst = [math.exp(-i / 2400.0) for i in range(24000)]
        signal = [0.0] * 24000
        for start, amp in ((0.5, 0.1), (2.0, 0.4), (3.5, 0.2)):
            at = int(start * RATE)
            signal += [0.0] * max(0, at + len(burst) - len(signal))
            for i, x in enumerate(burst):
                signal[at + i] += amp * x
        windows = wm.loudest_windows(signal, RATE, 300, count=3, apart_s=1.0)
        self.assertEqual([round(w["start_s"], 1) for w in windows], [0.5, 2.0, 3.5])
        self.assertEqual(len(wm.loudest_windows(signal, RATE, 300, count=5, apart_s=1.0)), 3)

    def test_1350_says_how_many_plucks_its_mean_is_of(self):
        out = self.karplus_out()
        out["readings"]["karplus"]["110"] = dict(out["readings"]["karplus"]["110"], plucks=20, spread_db=[-36.0, -28.0])
        self.assertIn("mean of 20 plucks, -36.0 to -28.0 dB", judge.karplus_level(out)[1])

    def test_1392_s_table_lists_each_type_alone_and_seven_of_the_cheapest(self):
        out = {"tier": "standard", "cpu_limited": True, "seconds": 15,
               "single": {"wave": 0, "fm": 12, "karplus": 3}, "seven": {"key": "wave", "xruns": 40}}
        verdict, what = judge.type_costs(out)
        self.assertEqual(verdict, "PROXY")
        self.assertIn("one voice: wave 0, karplus 3, fm 12", what)
        self.assertIn("seven voices of wave: 40", what)
        self.assertEqual(judge.type_costs(dict(out, cpu_limited=False))[0], "FAILED")

    def test_a_pluck_s_level_is_its_loudest_window_whatever_its_level(self):
        # a quiet pluck (-60 dB peak) after a quieter one: the louder, later window
        quiet = [1e-4 * math.exp(-i / 4800.0) for i in range(48000)]
        loud = [1e-3 * math.exp(-i / 4800.0) for i in range(48000)]
        level = wm.loudest_window([0.0] * 4800 + quiet + loud, RATE, 300)
        self.assertAlmostEqual(level["start_s"], 1.1, delta=0.02)
        self.assertAlmostEqual(level["peak_db"], -60.0, delta=0.1)
        self.assertLess(level["rms_db"], -60.0)
        self.assertIsNone(wm.loudest_window([0.0] * 48000, RATE, 300))

    def test_a_pluck_s_level_is_measured_over_its_first_300_ms_from_its_onset(self):
        signal = [0.0] * 24000 + sine(440, 1.0, amp=0.5)
        level = wm.onset_window(signal, RATE, 300)
        self.assertAlmostEqual(level["onset_s"], 0.5, places=2)
        self.assertAlmostEqual(level["rms_db"], 20 * math.log10(0.5 / math.sqrt(2)), places=0)
        self.assertAlmostEqual(level["peak_db"], 20 * math.log10(0.5), places=0)


class Section17(unittest.TestCase):
    def test_only_the_factory_module_s_own_lines_count_as_a_set_loading(self):
        lines = ["1796196151.402 including /home/we/dust/code/strata/lib/factory.lua",
                 "1796196152.000 factory: cuts: the line for v3_type is refused (standard tier)",
                 "1796196152.100 error loading factory file /x/factory.data: bad",
                 "1796196152.200 rig: status factory=none"]
        self.assertEqual(section17.factory_lines(lines),
                         ["factory: cuts: the line for v3_type is refused (standard tier)",
                          "error loading factory file /x/factory.data: bad"])

    def test_each_voice_s_first_start_is_read_from_sclang_s_lines(self):
        # only the starts within a few seconds of the first are the load's:
        # a later scene starts voices of its own
        lines = ["1.0 rig-voiceon 2 100.50", "1.0 rig-voiceon 0 100.40", "1.0 rig-voiceon 1 100.45",
                 "1.0 rig-voiceon 0 101.00", "1.0 rig-voiceon 4 126.00", "1.0 something else"]
        starts = section17.voice_starts(lines)
        self.assertEqual(starts["order"], [[1, 0.0], [2, 0.05], [3, 0.1]])
        self.assertAlmostEqual(starts["spread_s"], 0.1)
        self.assertEqual(starts["counts"], {"1": 2, "2": 1, "3": 1})
        # #1801: a voice whose first start falls outside the window is kept apart, with its time
        self.assertEqual(starts["later"], [[5, 25.6]])
        self.assertEqual(starts["window_s"], section17.START_WINDOW_S)
        self.assertIsNone(section17.voice_starts(["nothing"]))

    def test_the_first_scene_s_voices_are_read_from_the_installed_first_run_set(self):
        # review of #1801: the installed index's first-run set, its own scene 1's voices (`active`), one a voice
        from unittest.mock import Mock
        rig = Mock()
        for reply, expected in (("rig-first-scene-voices tide 1110000\n", ("tide", "1110000")),
                                ("rig-first-scene-voices tide 11?0000\n", ("tide", None)),
                                ("rig-first-scene-voices nil ???????\n", (None, None)),
                                ("lua: attempt to index a nil value\n", (None, None))):
            with self.subTest(reply=reply):
                rig.device.lua.return_value = reply
                self.assertEqual(section17.first_scene_active(rig), expected)
        sent = rig.device.lua.call_args[0][0]
        for part in ('"strata/factory/index.data"', "first_run", "set.scenes.data", "scenes[1]", ".voices",
                     ".active", "NUM_VOICES"):
            self.assertIn(part, sent)
        rig.device.lua.side_effect = RuntimeError("the REPL did not answer")
        self.assertEqual(section17.first_scene_active(rig), (None, None))

    @unittest.skipUnless(shutil.which("lua"), "needs Lua for the norns value protocol")
    def test_rejected_load_returns_a_value_and_the_next_event_is_measured(self):
        import section3, subprocess
        from unittest.mock import Mock, patch
        rig = Mock()
        device = norns.Device("unused.invalid")
        def local_lua(text, **kwargs):
            setup = 'rig={state=function() return {buffers={[8]={loads_sent=2,path="/old.wav",pending_loads={}}}} end}; '
            run = subprocess.run(["sh","-c","ulimit -v 4000000; exec lua -"], input=setup + text,
                                 capture_output=True, text=True, timeout=5)
            return run.stdout
        rig.device.lua_value.side_effect = device.lua_value
        def counter_ack(command, *, wait, until):
            return until
        rig.device.lua.side_effect = rig.device.sc.side_effect = counter_ack
        def count(owner, label, action, *, evidence_key):
            return {"event":label, evidence_key:action()}
        events = []
        with patch.object(device,"lua",side_effect=local_lua), patch.object(section17,"counted",side_effect=count), \
                patch.object(section3,"make_signals",return_value={"long":"/new.wav"}), \
                patch.object(section3,"wait_loaded",return_value=(4,"loaded")), patch.object(section3,"saved_paths_before",return_value=set()), \
                patch.object(section3,"remove_new_saves"), patch.object(section17,"session_scenes",return_value=["2","3","1"]):
            section17.collect_events(rig,["load","scenes"],events)
        self.assertIsNone(events[0]["loaded"]["tracked"])
        self.assertEqual(events[1]["landed"], ["2","3","1"])

    def test_no_synced_lines_only_between_observed_session_boundaries(self):
        with tempfile.TemporaryDirectory() as folder:
            paths = [os.path.join(folder, name) for name in ("sclang.txt", "matron.txt")]
            for path in paths:
                with open(path, "w") as handle:
                    handle.write("1.0 stale: no /synced from the server within 1 s\n2.0 begin\n"
                                 "3.0 current: no /synced from the server within 2 s\n4.0 end\n")
            self.assertEqual(section17.workload_console(folder, paths, "begin", "end"),
                             [os.path.basename(p) + ": current: no /synced from the server within 2 s" for p in paths])
            self.assertIsNone(section17.workload_console(folder, paths, "old", "end"))

    def test_the_session_take_checks_the_new_slot_eight_engine_reports(self):
        from itertools import chain, repeat
        from unittest.mock import patch

        class Clock:
            now = 0

            def monotonic(self):
                return self.now

            def sleep(self, seconds):
                self.now += seconds

        class Device:
            def __init__(self, reports, previous=3):
                self.previous = previous
                self.reports = chain(reports, repeat("0"))

            def lua_value(self, expression):
                if "records_sent" in expression:
                    return str(self.previous)
                if "buffers.status" in expression:
                    return "loaded"
                return "1"

            def sc_value(self, _expression, wait):
                return next(self.reports)

        class Rig:
            def __init__(self, reports):
                self.device = Device(reports)
                self.commands = []

            def report(self, command, _kind):
                self.commands.append(command)

        # Slot 8, take 4: -143 records, -151 ends, -159 cancels. Slot 7 and take 3 do
        # not prove that this event recorded anything, even with slot 8 already loaded.
        for reports, states in ((["-119", "-127", "-142", "-150", "143", "151"], []),
                                (["-143"], ["recording"]),
                                (["-151"], ["ended"]),
                                (["-143", "-159"], ["recording", "canceled"]),
                                (["-143", "-143", "-151"], ["recording", "ended"])):
            with self.subTest(reports=reports), patch.object(section17, "time", Clock()):
                rig = Rig(reports)
                take = section17.session_take(rig)
                self.assertEqual(take, {"number": 4, "states": states})
                self.assertIn('params:set("record_source", 1);', rig.commands[-1])
                self.assertIn('rig.goto_page("MAIN")', rig.commands[-1])

        with patch.object(section17, "time", Clock()):
            rig = Rig(["-47", "-55"])
            rig.device.previous = section17.MAX_RECORD_NUMBER
            self.assertEqual(section17.session_take(rig), {"number": 1, "states": ["recording", "ended"]})

    def test_the_time_into_a_dwell_counts_from_the_last_landing(self):
        polls = [{"t": 0.0, "scene": "3", "fading": "false"}, {"t": 1.0, "scene": "3", "fading": "true"},
                 {"t": 7.0, "scene": "4", "fading": "false"}, {"t": 12.5, "scene": "4", "fading": "false"}]
        self.assertEqual(section17.into_dwell(polls), 5.5)
        self.assertIsNone(section17.into_dwell(polls[:2]))  # fading now
        self.assertIsNone(section17.into_dwell(polls[:1]))  # no landing seen


class EngineProbe(unittest.TestCase):
    def test_a_whole_engine_has_no_fault(self):
        probe = startup.parse_probe("rig-probe t42 engine=1 voices=7 missing=", "t42")
        self.assertEqual(probe, {"engine": True, "voices": 7, "missing": [], "nodes": []})
        self.assertEqual(startup.probe_faults(probe), [])

    def test_a_missing_stage_is_its_filed_finding_naming_the_voice(self):
        probe = startup.parse_probe("rig-probe t1 engine=1 voices=7 missing=5", "t1")
        self.assertEqual(startup.probe_faults(probe), [("#1386", "voice 6's mix stage is not on the server")])

    def test_no_engine_after_a_load_is_its_filed_finding(self):
        probe = startup.parse_probe("rig-probe t1 engine=0 voices=7 missing=", "t1")
        self.assertEqual(startup.probe_faults(probe)[0][0], "#1387")

    def test_another_probe_s_line_is_not_read(self):
        self.assertIsNone(startup.parse_probe("rig-probe t1 engine=1 voices=7 missing=", "t2"))


class Connection(unittest.TestCase):
    def device_with_line_reader(self):
        # Matron tries each CR/LF-delimited line as an expression first, even
        # while it holds an incomplete statement (input.cc and lua_eval.cc).
        import subprocess
        device = norns.Device("example.invalid")
        def submit(port, language, wire, wait, until, **kwargs):
            for line in wire.replace("\r", "\n").split("\n"):
                self.assertLess(len(line.encode()), 4096)
            reader = """
local pending = ""
for line in io.lines() do
  local f = load("return "..line..";")
  if not f then
    local source = pending..line
    local err
    f,err = load(source)
    if not f and err:match("<eof>$") then pending=source.."\\n" else pending="" end
  end
  if f then local ok,v=pcall(f); if not ok then print(v) end end
end"""
            return subprocess.run(["lua", "-e", reader], input=wire.replace("\r","\n")+"\n",
                                  text=True, capture_output=True, check=True, timeout=10).stdout
        device.repl = submit
        return device

    def test_matron_keeps_the_restore_action_in_one_lexical_scope(self):
        from types import SimpleNamespace
        device = self.device_with_line_reader()
        setup = """local s={scene_file={}, locked={}, lib={data_files={},voice_presets={}}}
local voices={}; for i=1,7 do voices[i]={locked=i==7} end
s.lib.data_files.read=function(path) assert(path=="/private/state.data")
  return {page="FX",fx_row=4,scene=0,voices=voices} end
local names,draws=0,0
s.lib.voice_presets.restore_name=function() names=names+1 end
rig={state=function() return s end,goto_page=function(page) assert(page=="FX") end}
redraw=function() assert(s.current_scene==0 and s.fx_row==4 and s.locked[7]); draws=draws+1 end
local folder="/private"
"""
        section16.lua_action(SimpleNamespace(device=device), setup + section16.CASE_META_RESTORE +
                             "assert(names==7 and draws==1);")

    def test_matron_keeps_long_sources_comments_literal_bytes_and_errors(self):
        device = self.device_with_line_reader()
        for count in (1, 3000):
            payload = '☃"\\9' * count
            expression = '(function() -- a line comment\r\nlocal value=[=[' + payload + '\nline]=]\nreturn #value end)()'
            self.assertEqual(device.lua_value(expression), str(len(payload.encode())+5))
        with self.assertRaises(norns.RigError):
            device.lua_value('(function()\nerror("restore refused")\nreturn true end)()')

    def test_a_failed_driver_load_never_prints_its_completion(self):
        device = self.device_with_line_reader()
        with tempfile.NamedTemporaryFile("w", suffix=".lua") as handle:
            handle.write('print("rig-file-done preparing driver"); error("broken driver")\n'); handle.flush()
            with self.assertRaisesRegex(norns.RigError, "broken driver"):
                device.lua_file(handle.name)

    def test_lost_save_acknowledgement_cannot_authorize_removing_a_failed_recovery(self):
        from unittest.mock import Mock, patch
        device = norns.Device("example.invalid")
        device.ssh = lambda *args: "/private"
        marks = []
        def confused(_port, _language, _text, _wait, until):
            marks.append(until)
            return "" if len(marks) == 1 else marks[0] + "true\nlua: restore failed\n"
        device.repl = confused
        rig = Mock(device=device)
        with patch.object(section16, "case_files") as files, patch.object(section16, "remove_case_files") as remove:
            with self.assertRaises(norns.RigError):
                section16.save_case_state(rig)
            self.assertEqual(files.call_args.args[-1], "restore")
            remove.assert_not_called()

    def test_a_late_or_prefix_only_file_ack_cannot_finish_the_next_load(self):
        device = norns.Device("example.invalid")
        marks = []
        def confused(_port, _language, _text, _wait, until, **kwargs):
            marks.append(until)
            if len(marks) == 1:
                return "ready\n" + until + "\n"
            return marks[0] + "\n" + until + " still preparing\n"
        device.repl = confused
        with tempfile.NamedTemporaryFile("w", suffix=".lua") as handle:
            self.assertIn("ready\n", device.lua_file(handle.name, until="ready"))
            with self.assertRaises(norns.RigError):
                device.lua_file(handle.name, until="ready")

    def test_a_lua_file_ends_on_its_own_last_line_never_on_the_wait(self):
        import norns
        sent = []
        device = norns.Device("example.invalid")
        device.repl = lambda port, language, text, wait, until, **kwargs: sent.append((text, wait, until)) or until + "\n"
        with tempfile.NamedTemporaryFile("w", suffix=".lua", delete=False) as handle:
            handle.write("return {}\n")
        try:
            device.lua_file(handle.name)
        finally:
            os.remove(handle.name)
        text, wait, until = sent[0]
        self.assertTrue(until, "a file run waits for its own end line, not the whole wait")
        self.assertTrue(text.rstrip().endswith('print("%s")' % until), text[-80:])


class Landing10(unittest.TestCase):
    def setUp(self):
        inside_window(self)  # these steps' stand-ins run inside the set-aside window (#1792)

    def test_live_post_reload_soak_binds_even_a_legacy_reload_file(self):
        import landing10
        import section3
        from rig import Rig
        from unittest.mock import Mock, patch
        with tempfile.TemporaryDirectory() as folder:
            r = Rig("offline.invalid", folder)
            r.device = Mock()
            r.device.lua_value.return_value = "false"
            r.scene = lambda: {"scene": "1", "running": "1111111"}
            r.load_script = r.listen = r.report = lambda *args: None
            def quiet(observation):
                observation["console_coverage"] = observed_consoles()
                return [], []
            r.quiet = quiet
            r.sample = lambda: dict(t=1, sclang_pid="1", scsynth_pid="2", matron_pid="3")
            r.write_json_atomic("expected.json", {"commit": "aaaaaaaa"})
            old = self.reload_out(matron_faults=[], before=dict(free_s="none", alloc_s="none", load_s="none"))
            r.save_json("L10", "reloads", old, run={"commit": "aaaaaaaa", "date": "2026-11-30 10:00"})
            with patch.object(section3, "make_signals", return_value={}), \
                    patch.object(section3, "saved_paths_before", return_value=[]), \
                    patch.object(section3, "remove_new_saves", return_value=[]):
                r.verdict("#1387", judge.FAILED, "heard at the device", "L10/reloads.json", override="by ear")
                landing10.soak_after_reload(r, "0")
            raw = r.read_json("L10/soak.json", {})
            self.assertTrue(raw.get("reload_capture_id"))
            row = r.read_json("verdicts.json", {})["#1387"]
            self.assertIn("L10/soak.json", row["evidence"])
            self.assertNotIn("override", row)  # #1387 rests on this soak: the step's own row (#1800)

    def test_post_reload_soak_can_prove_a_crash_before_any_reload_series(self):
        import landing10
        import rejudge
        from rig import Rig
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as folder:
            r = Rig("offline.invalid", folder)
            r.load_script = lambda: None
            dirty = {"minutes": 30, "pids": {"sclang": ["1", "3"], "scsynth": ["2"], "matron": ["4"]}}
            def capture(rig, *args, **kwargs):
                rig.save_json("L10", "soak", dirty)
            with patch("sections.soak", side_effect=capture):
                landing10.soak_after_reload(r)
            for replay in (False, True):
                if replay:
                    r.write_json_atomic("verdicts.json", {})
                    rejudge.rejudge(r, only=["#1387"])
                row = r.read_json("verdicts.json", {})["#1387"]
                self.assertEqual(row["verdict"], judge.FAILED)
                self.assertIn("sclang restarted", row["what"])
                self.assertEqual(row["evidence"], "L10/soak.json")

    def test_a_live_post_reload_soak_keeps_the_hand_overrides_of_the_rows_it_does_not_measure(self):
        # review of #1800: soak_after_reload judges #1384 and #1386 again from the saved L10/reloads.json, which
        # it does not measure: a rejudge, which never drops a hand override; #1387, which it measures, it writes
        import landing10
        from pathlib import Path
        from rig import Rig
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as folder:
            r = Rig("offline.invalid", folder)
            r.load_script = lambda: None
            r.save_json("L10", "reloads", self.reload_out(matron_faults=[], before=dict(
                free_s="none", alloc_s="none", load_s="none")), run={"commit": "aaaaaaaa", "date": "2026-11-30 10:00"})
            for item in ("#1384", "#1386", "#1387"):
                r.verdict(item, judge.FAILED, "heard at the device", "L10/reloads.json", override="judged by ear")
            before = r.read_json("verdicts.json", {})
            clean = {"minutes": 30, "pids": {"sclang": ["1", "1"], "scsynth": ["2", "2"], "matron": ["4", "4"]}}
            with patch("sections.soak", side_effect=lambda rig, *args, **kwargs: rig.save_json("L10", "soak", clean)):
                landing10.soak_after_reload(r)
            after = r.read_json("verdicts.json", {})
            # this soak binds to no reload series, so #1387 rests on the reloads alone: its override stays too
            for item in ("#1384", "#1386", "#1387"):
                self.assertEqual(after[item], before[item], item)
            log = Path(r.log_path).read_text()
            self.assertIn("step soak_after_reload #1384: a hand override (judged by ear): left as it is", log)

    def test_reload_graph_survives_selected_replay_only_for_its_capture(self):
        import landing10
        import rejudge
        from rig import Rig
        for legacy in (False, True):
            with self.subTest(legacy=legacy), tempfile.TemporaryDirectory() as folder:
                r = Rig("offline.invalid", folder)
                run = {"commit": "aaa", "date": "2026-12-03 12:00"}
                out = self.reload_out(capture_id="A", matron_faults=[],
                                      before=dict(free_s="0", alloc_s="0", load_s="0", loads=2,
                                                  cutoff="2026-12-03 11:00:00"))
                r.save_json("L10", "reloads", out, run=run)
                soak = {"minutes": 30, "reload_capture_id": "A", "console_coverage": observed_consoles(),
                        "pids": {key: ["1"] for key in judge.SOAK_PROCESSES}}
                r.save_json("L10", "soak", soak, run=run)
                r.write_json_atomic("recurrences.json", {"#1386": [{"at": "2026-12-01 01:00:00"}]})
                r.note_probe(startup.parse_probe("rig-probe t1 engine=1 voices=7 missing= nodes=master", "t1"),
                             "probe/master.txt")
                landing10.judge_reloads(r)
                items = ("#1384", "#1386", "#1387")
                rows = r.read_json("verdicts.json", {})
                for item in items:
                    self.assertEqual((rows[item]["verdict"], rows[item]["engine_broken"]),
                                     (judge.FAILED, list(r.engine_broken)))
                if legacy:
                    for row in rows.values():
                        row.pop("evidence_ids", None)
                        row.pop("probe_ids", None)
                    r.write_json_atomic("verdicts.json", rows)
                    ledger = r.read_json("runs.json", {})
                    for record in ledger.values():
                        record.pop("file_id", None)
                    r.write_json_atomic("runs.json", ledger)
                for _ in range(2):
                    for item in items:
                        self.assertEqual(rejudge.rejudge(r, only=[item]), [item])
                        row = r.read_json("verdicts.json", {})[item]
                        self.assertEqual((row["verdict"], row.get("engine_broken")),
                                         (judge.FAILED, list(r.engine_broken)))
                r.save_json("L10", "reloads", dict(out, capture_id="B"), run=run)
                r.save_json("L10", "soak", dict(soak, reload_capture_id="B"), run=run)
                rejudge.rejudge(r, only=items)
                for item in items:
                    row = r.read_json("verdicts.json", {})[item]
                    self.assertEqual(row["verdict"], judge.PASSED)
                    self.assertNotIn("engine_broken", row)
                r.write_json_atomic("recurrences.json", {"#1386": [{"at": "2026-12-03 12:00:01",
                                                                     "what": "voice 4 missing", "evidence": "probe"}]})
                rejudge.rejudge(r, only=["#1386"])
                row = r.read_json("verdicts.json", {})["#1386"]
                self.assertEqual(row["verdict"], judge.FAILED)
                self.assertIn("voice 4 missing", row["what"])
                self.assertNotIn("engine_broken", row)

    def test_omitted_recurrence_ledger_keeps_an_observed_failure_only_on_its_reload(self):
        import landing10
        import rejudge
        from rig import Rig
        for historical in (True, False):
            with self.subTest(historical=historical), tempfile.TemporaryDirectory() as folder:
                r = Rig("offline.invalid", folder)
                run = {"commit": "aaa", "date": "2026-12-03 12:00"}
                out = self.reload_out(matron_faults=[], before=dict(free_s="0", alloc_s="0", load_s="0",
                                                                    cutoff="2026-12-03 11:00:00", loads=2))
                r.save_json("L10", "reloads", out, run=run)
                when = "2026-12-01 00:00:00" if historical else "2026-12-03 12:00:00"
                r.write_json_atomic("recurrences.json", {"#1386": [{"at": when, "what": "missing mix stage"}]})
                if historical:
                    r.engine_broken = ("missing master", "probe/master.txt")
                landing10.judge_reloads(r)
                old = r.read_json("verdicts.json", {})["#1386"]
                self.assertEqual(old["verdict"], judge.FAILED)
                os.remove(os.path.join(folder, "recurrences.json"))
                for _ in range(2):
                    rejudge.rejudge(r, only=["#1386"])
                    self.assertEqual(r.read_json("verdicts.json", {})["#1386"], old)
                r.save_json("L10", "reloads", out, run=run)
                rejudge.rejudge(r, only=["#1386"])
                row = r.read_json("verdicts.json", {})["#1386"]
                self.assertEqual(row["verdict"], judge.NOT_DONE)
                self.assertNotIn("engine_broken", row)

    def test_soak_probe_belongs_only_to_the_linked_soak(self):
        import landing10
        import rejudge
        from rig import Rig
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as folder:
            r = Rig("offline.invalid", folder)
            r.write_json_atomic("expected.json", {"commit": "aaa"})
            out = self.reload_out(capture_id="A", matron_faults=[],
                                  before=dict(free_s="0", alloc_s="0", load_s="0", loads=2,
                                              cutoff="2026-12-03 11:00:00"))
            r.save_json("L10", "reloads", out)
            soak = {"minutes": 30, "console_coverage": observed_consoles(),
                    "pids": {key: ["1"] for key in judge.SOAK_PROCESSES}, "reload_capture_id": "A"}
            def load():
                r.note_probe(startup.parse_probe("rig-probe t1 engine=1 voices=7 missing= nodes=master", "t1"),
                             "probe/soak.txt")
            r.load_script = load
            with patch("sections.soak", side_effect=lambda *args, **kw: r.save_json("L10", "soak", soak)):
                landing10.soak_after_reload(r)
            for _ in range(2):
                rows = r.read_json("verdicts.json", {})
                self.assertEqual(rows["#1387"]["probe_ids"], [rows["#1387"]["evidence_ids"]["L10/soak.json"]])
                self.assertNotIn("engine_broken", rows["#1384"])
                self.assertNotIn("engine_broken", rows["#1386"])
                rejudge.rejudge(r, only=["#1384", "#1386", "#1387"])
            os.remove(os.path.join(folder, "L10/reloads.json"))
            rejudge.rejudge(r, only=["#1387"])
            self.assertEqual(r.read_json("verdicts.json", {})["#1387"]["verdict"], judge.FAILED)
            r.save_json("L10", "soak", dict(soak, reload_capture_id="B"))
            rejudge.rejudge(r, only=["#1387"])
            row = r.read_json("verdicts.json", {})["#1387"]
            self.assertEqual(row["verdict"], judge.NOT_YET)
            self.assertNotIn("engine_broken", row)

    def test_an_unrelated_soak_cannot_clear_an_omitted_reloads_measured_failure(self):
        import rejudge
        from rig import Rig
        with tempfile.TemporaryDirectory() as folder:
            r = Rig("offline.invalid", folder)
            run = {"commit": "aaa", "date": "2026-12-03 12:00"}
            raw = self.reload_out(capture_id="A", matron_faults=[], before=dict(free_s="0", alloc_s="0", load_s="0"))
            raw["reloads"][1]["df20_after"] = 9
            soak = {"minutes": 30, "pids": {key: ["1"] for key in judge.SOAK_PROCESSES},
                    "console_coverage": observed_consoles(), "reload_capture_id": "A"}
            r.save_json("L10", "reloads", raw, run=run)
            r.save_json("L10", "soak", soak, run=run)
            rejudge.rejudge(r, only=["#1387"])
            old = r.read_json("verdicts.json", {})["#1387"]
            self.assertIn("DF20 5 to 9", old["what"])
            os.remove(os.path.join(folder, "L10/reloads.json"))
            r.save_json("L10", "soak", dict(soak, reload_capture_id="B"), run=run)
            rejudge.rejudge(r, only=["#1387"])
            self.assertEqual(r.read_json("verdicts.json", {})["#1387"], old)

    def test_replaying_a_pre_id_reload_keeps_both_generations_of_explicit_soak_links(self):
        import landing10
        import rejudge
        from rig import Rig
        for link_before_id in (True, False):
            with self.subTest(link_before_id=link_before_id), tempfile.TemporaryDirectory() as folder:
                r = Rig("offline.invalid", folder)
                run = {"commit": "aaa", "date": "2026-12-03 12:00"}
                out = self.reload_out(matron_faults=[], before=dict(free_s="0", alloc_s="0", load_s="0"))
                r.save_json("L10", "reloads", out, run=run)
                r.write_json_atomic("runs.json", {"L10/reloads.json": run})
                r.engine_broken = ("missing master", "probe/master.txt")
                r.verdict("#1384", judge.PASSED, "old reading", evidence="L10/reloads.json, L10/matron-*.txt")
                r.engine_broken = None
                if not link_before_id:
                    rejudge.rejudge(r, only=["#1384"])
                origin = r.read_json("runs.json", {})["L10/reloads.json"]
                soak = {"minutes": 30, "reload_capture_id": landing10.reload_capture_id(out, origin),
                        "pids": {key: ["1"] for key in judge.SOAK_PROCESSES}, "console_coverage": observed_consoles()}
                r.save_json("L10", "soak", soak, run=dict(run, date="2026-12-03 13:00"))
                for _ in range(2):
                    rejudge.rejudge(r, only=["#1384"])
                    rejudge.rejudge(r, only=["#1387"])
                    row = r.read_json("verdicts.json", {})["#1387"]
                    self.assertEqual(row["verdict"], judge.PASSED)
                    self.assertIn("L10/soak.json", row["evidence"])

    def test_legacy_soak_cannot_certify_a_second_reload_in_the_same_minute(self):
        import rejudge
        from rig import Rig
        run = {"commit": "aaa", "date": "2026-12-03 15:01"}
        for ids, second in ((["1"], "B"), (["1", "3"], "B"), (["1"], "A"), (["1", "3"], "A")):
            with self.subTest(ids=ids, second=second), tempfile.TemporaryDirectory() as folder:
                r = Rig("offline.invalid", folder)
                out = self.reload_out(matron_faults=[], before=dict(free_s="none", alloc_s="none", load_s="none"))
                out["reloads"] *= 25
                out["times"] *= 25
                out["count"] = 50
                r.save_json("L10", "reloads", dict(out, tag="A"), run=run)
                r.save_json("L10", "soak", {"pids": {"sclang": ids, "scsynth": ["2"], "matron": ["4"]}}, run=run)
                rejudge.rejudge(r, only=["#1387"])
                r.save_json("L10", "reloads", dict(out, tag=second), run=run)
                rejudge.rejudge(r, only=["#1387"])
                row = r.read_json("verdicts.json", {})["#1387"]
                self.assertEqual(row["verdict"], judge.NOT_YET)
                self.assertNotIn("L10/soak.json", row["evidence"])

    def test_an_older_linked_soak_cannot_substitute_for_a_lost_newer_crash(self):
        import hashlib
        import rejudge
        from pathlib import Path
        from rig import Rig
        a = {"commit": "aaaa", "date": "2026-12-03 15:01"}
        for date in ("2026-12-03 15:01", "2026-12-03 16:01"):
            with self.subTest(date=date), tempfile.TemporaryDirectory() as folder:
                r = Rig("offline.invalid", folder)
                out = self.reload_out(matron_faults=[], before=dict(free_s="none", alloc_s="none", load_s="none"))
                out["reloads"] *= 25
                out["times"] *= 25
                out.update(count=50, capture_id="a" * 32)
                reloads = Path(r.save_json("L10", "reloads", out, run=a))
                clean = {"pids": {key: ["1"] for key in judge.SOAK_PROCESSES}, "reload_capture_id": out["capture_id"],
                         "console_coverage": observed_consoles()}
                r.save_json("L10", "soak", clean, run=a)
                dirty = dict(clean, pids=dict(clean["pids"], sclang=["1", "3"]))
                newest = Path(r.save_json("L10", "soak", dirty, run=dict(a, date=date)))
                rejudge.rejudge(r, only=["#1387"])
                row = r.read_json("verdicts.json", {})["#1387"]
                self.assertEqual(row["verdict"], judge.FAILED)
                self.assertEqual(row["capture_ids"]["soak"]["sha256"], hashlib.sha256(newest.read_bytes()).hexdigest())
                newest.unlink()
                rejudge.rejudge(r, only=["#1387"])
                self.assertEqual(r.read_json("verdicts.json", {})["#1387"], row)
                self.assertEqual(row["capture_ids"]["reloads"]["sha256"], hashlib.sha256(reloads.read_bytes()).hexdigest())
                # An actual later clean capture of these same reloads is eligible.
                r.save_json("L10", "soak", dict(clean, minutes=35), run=dict(a, date="2026-12-03 17:01"))
                rejudge.rejudge(r, only=["#1387"])
                self.assertEqual(r.read_json("verdicts.json", {})["#1387"]["verdict"], judge.PASSED)

    def test_post_reload_soak_follows_its_reload_capture_across_reruns(self):
        from pathlib import Path
        from rig import Rig
        import rejudge
        dirty = {"pids": {"sclang": ["1", "3"], "scsynth": ["2"], "matron": ["4"]}, "minutes": 30}
        clean = dict(dirty, pids={key: ["1"] for key in judge.SOAK_PROCESSES}, console_coverage=observed_consoles())
        a = {"commit": "aaaaaaaa", "date": "2026-12-03 12:01"}
        for b in [dict(a, commit="bbbbbbbb", date="2026-12-03 13:02"), dict(a, date="2026-12-03 13:02")]:
            with self.subTest(b=b), tempfile.TemporaryDirectory() as folder:
                r = Rig("offline.invalid", folder)
                reloads = self.reload_out(matron_faults=[], before=dict(free_s="none", alloc_s="none", load_s="none"))
                reloads["reloads"] *= 25
                reloads["times"] *= 25
                reloads["count"] = 50
                r.save_json("L10", "reloads", reloads, run=a)
                r.save_json("L10", "soak", dirty, run=a)
                def replay():
                    rejudge.rejudge(r, only=["#1387"])
                    return r.read_json("verdicts.json", {})["#1387"]
                original = replay()
                self.assertEqual(original["verdict"], judge.FAILED)
                r.save_json("L10", "soak", clean, run=b)
                archive = next(Path(folder, "L10").glob("soak-*.json"))
                again = replay()
                self.assertEqual((again["commit"], again["what"]), (a["commit"], original["what"]))
                self.assertIn(archive.name, again["evidence"])
                archive.unlink()
                self.assertEqual(replay(), again)
                # A new linked pair, including a repeat on the very same commit/minute.
                r.save_json("L10", "reloads", dict(reloads, capture_id="b" * 32), run=b)
                r.save_json("L10", "soak", dict(clean, reload_capture_id="b" * 32), run=b)
                new = replay()
                self.assertEqual((new["verdict"], new["commit"]), (judge.PASSED, b["commit"]))

    def test_missing_post_reload_soak_never_hides_a_new_reload_failure_or_certifies_a_pass(self):
        import landing10
        from rig import Rig
        with tempfile.TemporaryDirectory() as folder:
            r = Rig("offline.invalid", folder)
            for observed, want in [(judge.PASSED, judge.NOT_YET), (judge.FAILED, judge.FAILED)]:
                r.verdict("#1387", judge.PASSED, "prior clean run", evidence="L10/reloads.json, L10/soak.json")
                landing10.verdict_1387(r, observed, "new reload evidence")
                row = r.read_json("verdicts.json", {})["#1387"]
                self.assertEqual(row["verdict"], want)
                self.assertIn("new reload evidence", row["what"])

    def test_missing_post_reload_soak_keeps_a_measured_crash(self):
        import rejudge
        from pathlib import Path
        from rig import Rig
        with tempfile.TemporaryDirectory() as folder:
            r = Rig("offline.invalid", folder)
            r.device = None
            reloads = self.reload_out(matron_faults=[], before=dict(free_s="none", alloc_s="none", load_s="none"))
            reloads["reloads"] *= 25
            reloads["times"] *= 25
            reloads["count"] = 50
            r.save_json("L10", "reloads", reloads)
            soak = {"pids": {"sclang": ["1", "3"], "scsynth": ["2"], "matron": ["4"]}, "minutes": 30}
            file = Path(r.save_json("L10", "soak", soak))
            rejudge.rejudge(r, only=["#1387"])
            saved = r.read_json("verdicts.json", {})["#1387"]
            self.assertEqual(saved["verdict"], judge.FAILED)
            file.unlink()
            rejudge.rejudge(r, only=["#1387"])
            self.assertEqual(r.read_json("verdicts.json", {})["#1387"], saved)
            self.assertIn("no L10/soak.json", Path(r.log_path).read_text())
            r.save_json("L10", "soak", soak)
            rejudge.rejudge(r, only=["#1387"])
            self.assertEqual(r.read_json("verdicts.json", {})["#1387"]["what"], saved["what"])

    """The device checks the fixes for #1377, #1380 and #1384 to #1389 owe (landing10.py)."""

    CONSOLE = ["100.000 free engine: an Engine_Strata", "100.000 CroneEngine.free", "100.400 a CroneAudioContext",
               "102.400 -- crone: done loading engine, starting reports",
               "200.000 free engine: an Engine_Strata", "200.300 a CroneAudioContext",
               "201.900 -- crone: done loading engine, starting reports"]

    def reload_out(self, **change):
        out = {"console_coverage": observed_consoles(), "count": 2, "reloads": [{"df20_before": 5, "df20_after": 5, "missing": [], "voices": 7, "nodes": [],
                                        "load_s": 8.0}, {"df20_before": 5, "df20_after": 5, "missing": [],
                                                         "voices": 7, "nodes": [], "load_s": 7.0}],
               "times": judge.engine_times(self.CONSOLE), "missing_lines": [], "unfinished_lines": []}
        out.update(change)
        return out

    def test_an_engine_s_free_and_alloc_are_timed_from_crone_s_lines(self):
        self.assertEqual(judge.engine_times(self.CONSOLE), [{"free_s": 0.4, "alloc_s": 2.0, "done": True},
                                                             {"free_s": 0.3, "alloc_s": 1.6, "done": True}])
        cut = self.CONSOLE[:5]
        self.assertEqual(judge.engine_times(cut)[-1], {"free_s": None, "alloc_s": None, "done": False})

    def test_fifty_reloads_pass_whole_and_fail_on_a_drop_a_stage_or_a_give_up(self):
        self.assertEqual(judge.reloads(self.reload_out())[0], "PASSED")
        dropped = self.reload_out()
        dropped["reloads"][1] = dict(dropped["reloads"][1], df20_after=9)
        verdict, what = judge.reloads(dropped)
        self.assertEqual(verdict, "FAILED")
        self.assertIn("DF20", what)
        staged = self.reload_out()
        staged["reloads"][0] = dict(staged["reloads"][0], missing=[3])
        self.assertIn("reload 1: voice 4's mix stage", judge.reloads(staged)[1])
        self.assertEqual(judge.reloads(self.reload_out(unfinished_lines=["strata: ... has not finished"]))[0],
                         "FAILED")
        self.assertEqual(judge.reloads(self.reload_out(times=judge.engine_times(self.CONSOLE[:5])))[0], "FAILED")
        # a first load with no engine running before it frees nothing
        first = self.reload_out(times=judge.engine_times(self.CONSOLE[4:]), first_had_engine=False)
        self.assertEqual(judge.reloads(first)[0], "PASSED")
        self.assertEqual(judge.reloads(dict(first, first_had_engine=True))[0], "FAILED")
        missing = judge.reloads(self.reload_out(missing_lines=["strata: node 1005 (voiceMix2) was missing"]))
        self.assertEqual(missing[0], "PASSED")
        self.assertIn("1 `was missing after the engine's start` line", missing[1])

    def test_a_reload_with_its_df20_unread_is_not_yet_never_unchanged_and_never_raises(self):
        # #1803: landing10.df20 returns None with no :DF20 line in /proc/net/udp
        for before, after in ((None, None), (5, None), (None, 5), ("5", 5), (5.0, 5), (True, 1), (-1, -1)):
            with self.subTest(before=before, after=after):
                out = self.reload_out()
                out["reloads"][1] = dict(out["reloads"][1], df20_before=before, df20_after=after)
                verdict, what = judge.reloads(out)
                self.assertEqual(verdict, judge.NOT_YET, what)
                self.assertIn("DF20 not read at reload 2", what)
                self.assertNotIn("DF20 unchanged", what)
                # a measured rise at another reload still fails
                out["reloads"][0] = dict(out["reloads"][0], df20_after=9)
                verdict, what = judge.reloads(out)
                self.assertEqual(verdict, judge.FAILED, what)
                self.assertIn("reload 1: DF20 5 to 9", what)
        out = self.reload_out()
        out["reloads"][0] = dict(out["reloads"][0], df20_before=0, df20_after=0)
        self.assertEqual(judge.reloads(out)[0], judge.PASSED)

    def test_1386_is_not_done_when_never_reproduced_before_the_fix(self):
        verdict, what = judge.reproduced_1386(self.reload_out(), before_seen=0, before_count=76)
        self.assertEqual(verdict, "NOT DONE")
        self.assertIn("not reproduced, as before the fix (0 of 76 reloads at the commit before it)", what)
        self.assertIn("rests on the engine check", what)
        staged = self.reload_out()
        staged["reloads"][0] = dict(staged["reloads"][0], missing=[3])
        self.assertEqual(judge.reproduced_1386(staged, before_seen=0, before_count=76)[0], "FAILED")
        # with a contrast (seen before the fix), none after is a pass
        self.assertEqual(judge.reproduced_1386(self.reload_out(), before_seen=5, before_count=50)[0], "PASSED")

    def test_1386_s_record_before_the_fix_is_read_from_the_evidence_not_the_code(self):
        import landing10
        cutoff = "2026-12-02 09:16:09"
        recurrences = {"#1386": [{"at": "2026-12-01 23:00:00", "what": "voice 3"},
                                 {"at": "2026-12-02 08:00:00", "what": "voice 5"}]}
        # the reloads' own record: the loads before the first reloads run, and only the recurrences timed before it
        out = {"before": {"loads": 50, "cutoff": cutoff}}
        self.assertEqual(landing10.before_1386(out, recurrences), (2, 50, []))
        # an older file with no cutoff: the loads from its load times' spread; how often #1386 showed before the fix
        # is unknown when recurrences.json holds it (None), and none when it does not
        old = {"before": {"load_s": "median 2.90 s (2.40 to 42.90, 76)"}}
        self.assertEqual(landing10.before_1386(old, {}), (0, 76, []))
        self.assertEqual(landing10.before_1386(old, recurrences), (None, 76, []))

    def test_1386_after_the_first_reloads_run_is_a_failure_of_the_fix_never_a_contrast(self):
        import landing10
        cutoff = "2026-12-02 09:16:09"
        later = {"at": "2026-12-02 11:30:00", "what": "voice 2's mix stage missing", "evidence": "4/probe-113000.txt"}
        recurrences = {"#1386": [{"at": "2026-12-01 23:00:00", "what": "voice 3"}, later]}
        seen, loads, after = landing10.before_1386({"before": {"loads": 50, "cutoff": cutoff}}, recurrences)
        self.assertEqual((seen, loads, after), (1, 50, [later]))
        verdict, what = judge.reproduced_1386(self.reload_out(), seen, loads, after=after)
        self.assertEqual(verdict, "FAILED")
        self.assertIn("2026-12-02 11:30:00", what)
        self.assertIn("4/probe-113000.txt", what)
        # a stage missing only after the fix, never before: still FAILED, never PASSED
        only_after = landing10.before_1386({"before": {"loads": 50, "cutoff": cutoff}}, {"#1386": [later]})
        self.assertEqual(judge.reproduced_1386(self.reload_out(), *only_after[:2], after=only_after[2])[0], "FAILED")
        # unknown before the fix: NOT DONE, saying so
        verdict, what = judge.reproduced_1386(self.reload_out(), None, 76)
        self.assertEqual(verdict, "NOT DONE")
        self.assertIn("not known", what)

    def test_times_before_counts_only_what_precedes_the_first_reloads_run(self):
        import landing10
        with tempfile.TemporaryDirectory() as folder:
            class Rig:
                out = folder

                def read_json(self, name, default=None):
                    return {"#1386": [{"at": "2026-12-02 09:00:00"}, {"at": "2026-12-02 10:00:00"}]}

                def run_of(self, evidence, judged_from=None):
                    return {"commit": None}
            with open(os.path.join(folder, "rig.log"), "w") as handle:
                handle.write("08:00:00 rig: Strata loaded in 3.0 s\n"
                             "09:16:09 %s 2026-12-02 09:16:09: 50 reloads\n"
                             "09:20:00 rig: Strata loaded in 9.0 s\n" % landing10.RELOADS_MARK)
            before = landing10.times_before(Rig())
            self.assertEqual((before["loads"], before["cutoff"]), (1, "2026-12-02 09:16:09"))
            self.assertEqual(landing10.before_1386({"before": before}, Rig().read_json("x"))[:2], (1, 1))
            # the marker earlier runs wrote (no date): the loads before it, the cutoff unknown
            with open(os.path.join(folder, "rig.log"), "w") as handle:
                handle.write("08:00:00 rig: Strata loaded in 3.0 s\n09:16:09 %s: 50 reloads\n" % landing10.OLD_MARK)
            before = landing10.times_before(Rig())
            self.assertEqual((before["loads"], before["cutoff"]), (1, None))

    def test_the_reloads_texts_take_the_commit_before_from_the_evidence(self):
        import landing10
        self.assertEqual(landing10.before_text({"commit": "2bb38fc4aaaa", "free_s": "a", "alloc_s": "b",
                                                "load_s": "c"}),
                         "at 2bb38fc4: engine free a, alloc b, script load c")
        self.assertTrue(landing10.before_text({"free_s": "a", "alloc_s": "b", "load_s": "c"}).startswith(
            "before the fix (commit not recorded): "))
        self.assertFalse(hasattr(landing10, "BEFORE_COMMIT"))

    def test_1384_fails_on_an_error_line_in_matron_s_stream(self):
        self.assertEqual(judge.reload_errors([], 3)[0], "PASSED")
        verdict, what = judge.reload_errors([("lua error", "lib/x.lua:3: invalid paramset index: v1_grain_pitch")], 3)
        self.assertEqual(verdict, "FAILED")
        self.assertIn("invalid paramset index", what)

    def test_1384_counts_norns_own_resume_line_apart_and_fails_on_any_other(self):
        resume = [("clock resume", "lua: /home/we/norns/lua/core/clock.lua:62: bad argument #1 to 'resume' (thread expected)"),
                  ("lua error", "stack traceback:"),
                  ("lua error", "\t/home/we/norns/lua/core/clock.lua:62: in function 'core/clock.resume'")]
        verdict, what = judge.reload_errors(resume, 50)
        self.assertEqual(verdict, judge.PASSED, what)  # documented as norns' own (#1410)
        self.assertIn("1 of norns' own", what)
        # the bound is the measured rate (7 in 50 reloads) and its Poisson margin, not one a reload: 7 lines in
        # 50 reloads pass, 15 still do, 16 and one a reload (50 in 50) fail
        self.assertEqual(judge.RESUME_LINES_PER_RELOAD, 0.14)
        self.assertEqual(judge.reload_errors(resume * 7, 50)[0], judge.PASSED)
        self.assertEqual(judge.reload_errors(resume * 15, 50)[0], judge.PASSED)
        verdict, what = judge.reload_errors(resume * 16, 50)
        self.assertEqual(verdict, judge.FAILED, what)
        self.assertIn("bound 15 in 50 reloads", what)
        self.assertEqual(judge.reload_errors(resume * 50, 50)[0], judge.FAILED)
        self.assertEqual(judge.reload_errors(resume * 4, 3)[0], judge.FAILED)
        paramset = ("lua error", "lib/x.lua:3: invalid paramset index: v1_grain_pitch")
        self.assertEqual(judge.reload_errors(resume + [paramset], 50)[0], judge.FAILED)
        # a traceback belongs to the resume only when it follows one
        self.assertEqual(judge.reload_errors([("lua error", "stack traceback:")], 50)[0], judge.FAILED)

    def backups(self, gone, unreadable=None, flashes=1, loaded=True):
        before = {"scenes.data.bak%s" % ("" if n == 1 else "." + str(n)): "sum%d" % n for n in range(1, 10)}
        kept = [before[name] for name in sorted(before, key=landing_number) if name != gone]
        after = {name: value for name, value in zip(sorted(before, key=landing_number), kept)}
        if unreadable:
            after = dict(after)
            ordered = [n for n in sorted(before, key=landing_number) if n not in (gone, unreadable)]
            after = {unreadable: before[unreadable]}
            names = [n for n in sorted(before, key=landing_number) if n != unreadable]
            for name, source in zip(names, ordered):
                after[name] = before[source]
        after["scenes.data.bak.9"] = "new"
        return {"before": before, "after": after, "gone": gone, "unreadable": unreadable, "loaded": loaded,
                "flashes": ["old scenes backup removed"] * flashes, "lines": ["scenes in no PSET kept as ..."]}

    def test_1385_passes_when_the_named_backup_gave_way_and_the_rest_moved_down(self):
        verdict, what = judge.backups_gave_way([self.backups("scenes.data.bak.2", unreadable="scenes.data.bak"),
                                                self.backups("scenes.data.bak.4")])
        self.assertEqual(verdict, "PASSED", what)
        # the name is the measured one, read from the contents (review finding 9)
        self.assertIn("trial 2: by content scenes.data.bak.4 gave way and bak.5 to bak.9 moved down a name", what)
        # a duplicate's content: the measured name is the first whose content changed, not the line's
        dup = self.backups("scenes.data.bak.4")
        dup["before"]["scenes.data.bak.4"] = dup["before"]["scenes.data.bak.7"]
        dup["gone"] = "scenes.data.bak.7"
        verdict, what = judge.backups_gave_way([dup])
        self.assertEqual(verdict, "FAILED")
        self.assertIn("the line named scenes.data.bak.7, the contents show scenes.data.bak.4", what)
        # a later backup that did not move down a name
        stuck = self.backups("scenes.data.bak.4")
        stuck["after"]["scenes.data.bak.6"] = "other"
        self.assertIn("did not move down a name", judge.backups_gave_way([stuck])[1])
        verdict, what = judge.backups_gave_way([self.backups("scenes.data.bak.4", flashes=2)])
        self.assertEqual(verdict, "FAILED")
        self.assertIn("2 flashes", what)
        lost = self.backups("scenes.data.bak.2", unreadable="scenes.data.bak")
        del lost["after"]["scenes.data.bak"]
        self.assertIn("scenes.data.bak (unreadable) not kept", judge.backups_gave_way([lost])[1])
        self.assertEqual(judge.backups_gave_way([self.backups("scenes.data.bak.4", loaded=False)])[0], "FAILED")

    def test_1389_passes_when_restore_takes_the_folder_back_whole(self):
        out = {"status": 0, "kept_left": [], "sums_before": {"a": "1"}, "sums_restored": {"a": "1"},
               "removed": ["scenes.data.bak", "scenes.data.bak.dropped"], "sets": ["tide", "cuts", "mirror", "chime"]}
        self.assertEqual(judge.restore_after_sets(out)[0], "PASSED")
        self.assertEqual(judge.restore_after_sets(dict(out, status=1, text="dust/data/strata holds more than a first "
                                                       "run writes, so nothing was removed\n  scenes.data.bak"))[0],
                         "FAILED")
        self.assertIn("a: 1 then 2", judge.restore_after_sets(dict(out, sums_restored={"a": "2"}))[1])

    def test_1389_with_the_kept_folder_listing_unread_is_not_yet_as_17_3_is(self):
        # #1804: the kept-folder listing is an observation; absent or not a list is not "none left" (#1583's rule)
        out = {"status": 0, "kept_left": [], "sums_before": {"a": "1", "b": "2"}, "sums_restored": {"a": "1", "b": "2"},
               "removed": ["scenes.data.bak"], "sets": ["tide", "cuts", "mirror", "chime"]}
        self.assertEqual(judge.restore_after_sets(out)[0], judge.PASSED)
        for kept in (None, "", "strata-kept-2026-12-07", {}, 0):
            with self.subTest(kept=kept):
                unread = dict(out, kept_left=kept)
                verdict, what = judge.restore_after_sets(unread)
                self.assertEqual(verdict, judge.NOT_YET, what)
                self.assertIn("kept folder directory not read", what)
                self.assertEqual(judge.restore({"sums_set_aside": out["sums_before"], "kept_left": kept,
                                                "sums_restored": out["sums_restored"],
                                                "status": {"first_run": "none"}})[0], judge.NOT_YET)
                # a measured fault still fails with the listing unread
                self.assertEqual(judge.restore_after_sets(dict(unread, sums_restored={"a": "9", "b": "2"}))[0],
                                 judge.FAILED)
        verdict, what = judge.restore_after_sets({k: v for k, v in out.items() if k != "kept_left"})
        self.assertEqual(verdict, judge.NOT_YET, what)
        self.assertEqual(judge.restore_after_sets(dict(out, kept_left=["dust/data/strata-kept-2026-12-07"]))[0],
                         judge.FAILED)

    def test_the_soak_after_a_reload_fails_only_on_a_crash_or_a_fault_line(self):
        summary = {"console_coverage": observed_consoles(), "minutes": 30, "pids": {"matron": ["5", "5"], "sclang": ["1", "1"], "scsynth": ["2", "2"]},
                   "faults": [], "xruns": {"strata": 4, "rig": 0, "reads": 180, "failed_reads": 0}}
        verdict, what = judge.soak_crash(summary)
        self.assertEqual(verdict, "PASSED")
        self.assertIn("xruns 4 of Strata's own and 0 charged to the recorder (#1388, not judged here)", what)
        crashed = dict(summary, pids={"matron": ["5"], "sclang": ["1", "3"], "scsynth": ["2", "2"]})
        self.assertIn("sclang restarted", judge.soak_crash(crashed)[1])
        collector = dict(summary, faults=[["sclang-1.txt", "grey count", "grey count error"]])
        self.assertEqual(judge.soak_crash(collector)[0], "FAILED")

    def test_the_flash_watch_s_line_gives_each_backup_flash(self):
        import landing10
        line = ("1796224890.102 rig: flashes seen=0.00:header:tide|0.00:hints:none|1.02:header:cuts|"
                "1.02:hints:old_scenes_backup_removed|2.53:header:none|4.41:hints:none")
        self.assertEqual(landing10.backup_flashes(line), ["1.02:hints:old_scenes_backup_removed"])
        self.assertEqual(landing10.backup_flashes("1.0 rig: flashes seen=0.00:hints:none"), [])

    def test_every_verdict_the_steps_give_names_an_issue_results_accepts(self):
        with open(os.path.join(HERE, "landing10.py"), encoding="utf-8") as handle:
            source = handle.read()
        keys = re.findall(r'rig\.verdict\("([^"]+)"', source) + re.findall(r'for issue in \(([^)]*)\)', source)
        names = [k.strip(' "') for key in keys for k in key.split(",") if k.strip(' "')]
        self.assertTrue(names)
        for name in names:
            self.assertRegex(name, results.ISSUE)

    def test_a_call_log_is_written_as_a_lua_table_of_calls(self):
        text = screens.calls_lua([["level", 15], ["move", 1, 9], ["text", 'a "b"\\'], ["rect", 17, 10, -16, 7],
                                  ["fill"]])
        self.assertEqual(text, 'return {\n{"level", 15},\n{"move", 1, 9},\n{"text", "a \\"b\\"\\\\"},\n'
                               '{"rect", 17, 10, -16, 7},\n{"fill"},\n}\n')
        self.assertIn('"\\195\\169"', screens.calls_lua([["text", "é"]]))

    @unittest.skipUnless(shutil.which("lua"), "the replay needs lua")
    def test_the_replay_paints_a_call_log_with_the_tree_s_screen_stub(self):
        # SCENES' cursor box: a rect, a box the other way round inside it, one fill; then a stroked line
        calls = [["clear"], ["level", 15], ["rect", 0, 9, 18, 9], ["rect", 17, 10, -16, 7], ["fill"],
                 ["level", 4], ["move", 20, 30.5], ["line", 40, 30.5], ["stroke"], ["move", 50, 40],
                 ["text_right", "AB"]]
        drawing = screens.replay(calls, page="SCENES", state="box")
        filled = [r for r in drawing["rects"] if r["filled"]]
        self.assertEqual(len(filled), 2)
        self.assertEqual({r["painted"] for r in filled}, {1})
        self.assertEqual(len(drawing["strokes"]), 1)
        self.assertEqual(drawing["strokes"][0]["painted"], 2)
        self.assertTrue(drawing["strokes"][0]["pixels"])
        self.assertEqual(drawing["texts"][0]["align"], "right")
        self.assertLess(drawing["texts"][0]["left"], 50)

    def screen_evidence(self):
        states = {name: {"explained_pixels": 0, "unexplained": [], "flagged": []}
                  for name in ("MAIN synth", "SCENES bank 1", "SEQ cleared", "BUFFER")}
        marked = {"box": [100, 52, 105, 55], "pixels": 24, "known": None}
        proof = {"explained_pixels": 0, "unexplained": [marked], "flagged": [marked],
                 "mark": {"before": [0] * 24, "after": [15] * 24, "render": [0] * 24}}
        checks = {
            "type_name_gap": {"state": "MAIN synth", "name_right": 97, "source_left": 104,
                              "intervening_levels": [0] * 6},
            "scenes_box_closed": {"state": "SCENES bank 1", "bounds": [0, 9, 17, 17],
                                  "lit": [18, 18, 9, 9], "clear_inside": 7},
            "stub_calls_equal": {name: {"state": name, "device": 42, "stub": 42, "first_difference": None}
                                 for name in states},
        }
        return states, proof, checks

    def test_main_resonator_gap_is_read_from_device_ink(self):
        texts = [{"text": "RESONAT", "x": 65, "y": 18, "level": 15, "align": "left"},
                 {"text": "synth", "x": 127, "y": 18, "level": 4, "align": "right"}]
        frame = {"page": "MAIN", "state": "MAIN synth", "texts": texts,
                 "inputs": {"state": {"selected_voice": 1, "voices": [{"name": "resonator"}]},
                            "params": {"v1_source": 1}}}
        device = [[0] * 128 for _ in range(64)]
        device[12][65:99] = [15] * 34
        device[19][105:127] = [4] * 22
        self.assertEqual(screens.main_gap(device, frame),
                         {"state": "MAIN synth", "name_right": 98, "source_left": 105, "intervening_levels": [0] * 6})
        device[17][104] = 15  # a type glyph touches the source label
        self.assertEqual(screens.main_gap(device, frame)["name_right"], 104)
        frame["inputs"]["state"]["voices"][0]["name"] = "sub"
        self.assertIsNone(screens.main_gap(device, frame))

    def test_scene_cursor_checks_every_pixel_on_all_four_sides(self):
        rect = {"x": 0, "y": 9, "w": 18, "h": 9, "level": 15, "filled": True}
        frame = {"page": "SCENES", "state": "SCENES bank 1", "rects": [rect],
                 "inputs": {"state": {"cursors": {"scene": 1}}}}
        device = [[0] * 128 for _ in range(64)]
        device[9][:18] = device[17][:18] = [15] * 18
        for y in range(10, 17):
            device[y][0] = device[y][17] = 15
        self.assertEqual(screens.scenes_box(device, frame),
                         {"state": "SCENES bank 1", "bounds": [0, 9, 17, 17], "lit": [18, 18, 9, 9],
                          "clear_inside": 7})
        device[11][0] = 2  # other dim ink cannot mask a missing cursor pixel
        self.assertEqual(screens.scenes_box(device, frame)["lit"], [18, 18, 8, 9])
        frame["inputs"]["state"]["cursors"]["scene"] = 2
        self.assertIsNone(screens.scenes_box(device, frame))

    @unittest.skipUnless(shutil.which("lua"), "the replay needs lua")
    def test_1476_screen_child_preserves_the_parent_workers_fixture(self):
        from pathlib import Path
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as folder:
            workers = Path(folder) / "workers"
            fake_parent = workers / "parent"
            fake_parent.mkdir(parents=True)
            (workers / "worker.sh").touch()
            fixture = fake_parent / "parent-fixture.txt"
            fixture.write_text("keep parent test data", encoding="utf-8")
            with patch.dict(os.environ, {"STRATA_TEST_DATA_ROOT": str(fake_parent) + "/"}):
                screens.replay([["clear"], ["level", 15], ["rect", 1, 2, 3, 4], ["fill"]])
                self.assertTrue(fixture.is_file(), "the replay deleted the parent worker's fixture")
                self.assertEqual(fixture.read_text(encoding="utf-8"), "keep parent test data")

    @unittest.skipUnless(shutil.which("lua"), "the independent renderer needs lua")
    def test_independent_stub_draw_uses_the_captured_input_instead_of_the_device_calls(self):
        import subprocess
        program = """
arg[0] = "test/pixel_test.lua"
package.path = "test/?.lua;" .. package.path
local h = require("helpers")
local context = h.load_strata()
h.finish_startup(context)
local rig = dofile("test/device/driver.lua")
local S = rig.state()
assert(S.lib.types.set(1, "resonator"))
params:set("v1_source", 1)
params:set("v1_grain_density", 7)
capture_scene(1)
capture_scene(3)
params:set("v2_seq_length", 12)
for _, frame in ipairs({{"MAIN", "MAIN synth"}, {"SCENES", "SCENES bank 1"},
                        {"SEQ", "SEQ cleared"}, {"BUFFER", "BUFFER"}}) do
  assert(rig.goto_page(frame[1]))
  h.real_print(rig.encode_json(rig.pixel_drawing(frame[1], frame[2])))
end
h.remove_tree(h.data_root)
"""
        repo = os.path.join(HERE, "..", "..")
        run = subprocess.run(["lua", "-"], cwd=repo, input=program, text=True, capture_output=True, timeout=30,
                             env=screens.lua_environment())
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        frames = [json.loads(line) for line in run.stdout.splitlines()]
        self.assertEqual(len(frames), 4)
        for frame in frames:
            with self.subTest(page=frame["page"]):
                stub = screens.stub_frame(frame)
                self.assertIsNone(screens.compare_calls(frame, stub)["first_difference"])
                broken = dict(frame, calls=[["clear"], ["move", 65, 18], ["text", "bogus"]])
                self.assertIsNotNone(screens.compare_calls(broken, stub)["first_difference"])
                other = dict(stub, inputs=dict(stub["inputs"], params={"v1_source": 10}))
                self.assertIsNone(screens.compare_calls(frame, other))
                if frame["page"] == "MAIN":
                    self.assertIn(["text", "RESONAT"], stub["calls"])
                    self.assertIn(["text_right", "7 /s"], stub["calls"])

    @unittest.skipUnless(shutil.which("lua"), "the independent renderer needs lua")
    def test_1475_cleared_seq_still_redraws_chain_reset_and_failed_output_status(self):
        import subprocess
        program = """
arg[0] = "test/pixel_chain_test.lua"
package.path = "test/?.lua;" .. package.path
local h = require("helpers")
local context = h.load_strata()
h.finish_startup(context)
local rig = dofile("test/device/driver.lua")
local S = rig.state()
assert(rig.goto_page("SEQ"))
S.patterns[1][1] = 15
capture_scene(1)
params:set("seq_chain_from", 1)
params:set("seq_chain_scenes", 1)
params:set("seq_chain_bars", 4)
params:set("seq_chain", 1)
S.register_step_output({name = "broken", play = function() error("broken on purpose") end})
pattern_clock_start()
context.clock.run_for(0.3)
params:set("seq_division_reset", 1)
assert(S.lib.sequencer.chain_place() == 1)
assert(S.lib.sequencer.reset_armed() and S.lib.sequencer.failed_outputs()[1] == "broken")
for _, steps in ipairs(S.patterns) do
  for step=1,#steps do steps[step]=0 end
end
h.real_print(rig.encode_json(rig.pixel_drawing("SEQ", "SEQ cleared")))
pattern_clock_stop()
params:set("seq_chain", 0)
pattern_clock_start()
context.clock.run_for(0.3)
params:set("seq_chain", 1)
local slot, bars = S.lib.sequencer.chain_place()
assert(slot == nil and bars == 1)
h.real_print(rig.encode_json(rig.pixel_drawing("SEQ", "SEQ cleared")))
h.remove_tree(h.data_root)
"""
        repo = os.path.join(HERE, "..", "..")
        done = subprocess.run(["lua", "-"], cwd=repo, input=program, text=True, capture_output=True, timeout=30,
                              env=screens.lua_environment())
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        running, waiting = map(json.loads, done.stdout.splitlines())
        text = " ".join(row["text"] for row in running["texts"])
        self.assertIn("S1", text)
        self.assertIn("reset", text)
        self.assertIn("broken", text)
        self.assertIn("[chain 1 bar]", " ".join(row["text"] for row in waiting["texts"]))
        for frame in (running, waiting):
            match = screens.compare_calls(frame, screens.stub_frame(frame))
            self.assertIsNone(match["first_difference"], match)

    def test_1477_another_ink_level_cannot_count_as_the_main_gap(self):
        frame = {"page": "MAIN", "state": "MAIN synth",
                 "texts": [{"text": "RESONAT", "x": 65, "y": 18, "level": 15, "align": "left"},
                           {"text": "synth", "x": 127, "y": 18, "level": 4, "align": "right"}],
                 "inputs": {"state": {"selected_voice": 1, "voices": [{"name": "resonator"}]},
                            "params": {"v1_source": 1}}}
        device = [[0] * 128 for _ in range(64)]
        device[12][65:97] = [15] * 32
        device[18][104:127] = [4] * 23
        clear = screens.main_gap(device, frame)
        self.assertTrue(judge.pixel_layout_check("#1377", {"type_name_gap": clear})[0])
        device[13][97:104] = [8] * 7
        occupied = screens.main_gap(device, frame)
        self.assertIs(judge.pixel_layout_check("#1377", {"type_name_gap": occupied})[0], False)

    def test_1585_only_the_visible_injected_pixels_prove_the_control(self):
        states, _, checks = self.screen_evidence()
        before = [[0] * 128 for _ in range(64)]
        before[52][100] = 15
        reference = [row[:] for row in before]
        for changed, expected in ((False, judge.FAILED), (True, judge.PASSED)):
            after = [row[:] for row in before]
            after[0][0] = 15
            if changed:
                for row in after[52:56]:
                    row[100:106] = [15] * 6
            proof = screens.compare(after, reference)
            proof["mark"] = screens.mark_levels(before, after, reference)
            for issue in ("#1377", "#1380"):
                self.assertEqual(judge.pixel_exact(states, proof, issue, checks)[0], expected)

    def test_1585_a_shift_without_a_painted_change_and_inconsistent_counts_cannot_qualify(self):
        device, render, calls = device_and_render()
        states, _, checks = self.screen_evidence()
        shifted = screens.compare(device, render, calls)
        self.assertGreater(shifted["explained_pixels"], 0)
        shifted["mark"] = screens.mark_levels(device, device, render)
        outside = {"box": [0, 0, 0, 0], "pixels": 1, "known": None}
        wrong_position = {"explained_pixels": 0, "unexplained": [outside], "flagged": [outside],
                          "mark": {"before": [0] * 24, "after": [15] * 24, "render": [0] * 24}}
        for issue in ("#1377", "#1380"):
            self.assertEqual(judge.pixel_exact(states, shifted, issue, checks)[0], judge.FAILED)
            self.assertNotEqual(judge.pixel_exact(states, wrong_position, issue, checks)[0], judge.PASSED)

    def test_1668_shifted_paint_inside_an_unrelated_flagged_box_is_not_detected(self):
        render = [[0] * 128 for _ in range(64)]
        for row in render[52:56]:
            row[100:106] = [15] * 6
        render[52][100] = 0
        before = [row[:] for row in render]
        for x, y in ((99, 51), (101, 51), (99, 53)):
            before[y][x] = 7
        after = [row[:] for row in before]
        after[52][100] = 15
        stroke = {"lines": [{"x1": 101, "y1": 52, "x2": 101, "y2": 53}]}
        for calls, detected in ((stroke, False), ({}, True)):
            with self.subTest(calls=calls):
                proof = screens.compare(after, render, calls)
                proof["mark"] = screens.mark_levels(before, after, render)
                self.assertEqual(proof["flagged"][0]["box"], [99, 51, 101, 53])
                self.assertIs(judge.pixel_mark(proof), detected)

    def test_1668_sparse_archived_box_leaves_membership_unread(self):
        _, proof, _ = self.screen_evidence()
        proof["mark"]["before"][1:] = proof["mark"]["render"][1:] = [15] * 23
        sparse = {"box": [99, 51, 101, 53], "pixels": 3, "known": None}
        proof.update(explained_pixels=1, unexplained=[sparse], flagged=[sparse])
        self.assertIsNone(judge.pixel_mark(proof))

    def test_1668_inconsistent_flagged_points_leave_the_mark_unread(self):
        _, proof, _ = self.screen_evidence()
        for points in ([[100, 52]] * 24, [[100, 52], [99, 52]], [[100, 52]]):
            with self.subTest(points=points):
                marked = dict(proof["flagged"][0], mark_points=points)
                proof.update(unexplained=[marked], flagged=[marked])
                self.assertIsNone(judge.pixel_mark(proof))

    def test_1478_marked_frame_regions_cannot_exceed_their_bounds(self):
        states, proof, checks = self.screen_evidence()
        impossible = {"box": [0, 0, 0, 0], "pixels": 8192, "known": None}
        bad = dict(proof, unexplained=[impossible], flagged=[impossible])
        self.assertEqual(judge.pixel_exact(states, bad, "#1377", checks)[0], judge.NOT_YET)
        self.assertEqual(judge.pixel_exact(states, proof, "#1377", checks)[0], judge.PASSED)

    def test_an_independent_redraw_of_the_wrong_page_or_an_uncleared_seq_is_unread(self):
        logs = [["clear"], ["text", "SEQ"]]
        inputs = {"version": 1, "page": "SEQ", "state": {"patterns": [[1] * 16 for _ in range(7)]}}
        uncleared = {"state": "SEQ cleared", "page": "SEQ", "inputs": inputs, "calls": logs}
        self.assertIsNone(screens.compare_calls(uncleared, uncleared))
        mislabeled = dict(uncleared, state="BUFFER")
        self.assertIsNone(screens.compare_calls(mislabeled, mislabeled))

    def test_1446_requires_the_marked_frame_control_to_be_read(self):
        states, proof, checks = self.screen_evidence()
        for issue in ("#1377", "#1380"):
            for unread in (None, {}, {"unexplained": [], "flagged": []}):
                with self.subTest(issue=issue, unread=unread):
                    self.assertEqual(judge.pixel_exact(states, unread, issue, checks)[0], judge.NOT_YET)
            verdict, what = judge.pixel_exact(states, states["MAIN synth"], issue, checks)
            self.assertEqual(verdict, judge.FAILED)
            self.assertIn("blind", what)
            self.assertEqual(judge.pixel_exact(states, proof, issue, checks)[0], judge.PASSED)

    def test_1447_distinguishes_exact_screen_comparisons_from_missing_readings(self):
        states, proof, checks = self.screen_evidence()
        for unread in ({}, None, {"explained_pixels": "0", "unexplained": [], "flagged": []}):
            with self.subTest(unread=unread):
                self.assertEqual(judge.pixel_exact(dict(states, **{"MAIN synth": unread}), proof,
                                                  "#1377", checks)[0], judge.NOT_YET)
        self.assertEqual(judge.pixel_exact(states, proof, "#1377", checks)[0], judge.PASSED)

    def test_1448_needs_the_states_named_by_each_screen_issue(self):
        states, proof, checks = self.screen_evidence()
        for issue, required in (("#1377", ("MAIN synth",)), ("#1380", tuple(states))):
            for state in required:
                with self.subTest(issue=issue, state=state):
                    incomplete = {name: frame for name, frame in states.items() if name != state}
                    verdict, what = judge.pixel_exact(incomplete, proof, issue, checks)
                    self.assertEqual(verdict, judge.NOT_YET, what)
                    self.assertIn(state, what)

    def test_1449_rejects_missing_or_unassociated_screen_measurements(self):
        states, proof, checks = self.screen_evidence()
        for edits in ({"type_name_gap": None}, {"type_name_gap": True}, {"stub_calls_equal": "yes"},
                      {"type_name_gap": dict(checks["type_name_gap"], state="SEQ cleared")},
                      {"stub_calls_equal": {"MAIN synth": {"state": "MAIN synth", "device": 42, "stub": 42}}},
                      {"stub_calls_equal": {"MAIN synth": checks["stub_calls_equal"]["SEQ cleared"]}}):
            with self.subTest(edits=edits):
                verdict, what = judge.pixel_exact(states, proof, "#1377", dict(checks, **edits))
                self.assertEqual(verdict, judge.NOT_YET, what)
        verdict, what = judge.pixel_exact(states, proof, "#1377",
                                          dict(checks, type_name_gap=dict(checks["type_name_gap"], name_right=103,
                                                                          intervening_levels=[])))
        self.assertEqual(verdict, judge.FAILED, what)
        scene = dict(checks["scenes_box_closed"], lit=[18, 18, 8, 9])
        verdict, what = judge.pixel_exact(states, proof, "#1380", dict(checks, scenes_box_closed=scene))
        self.assertEqual(verdict, judge.FAILED, what)
        solid = dict(checks["scenes_box_closed"], clear_inside=0)
        self.assertEqual(judge.pixel_exact(states, proof, "#1380", dict(checks, scenes_box_closed=solid))[0],
                         judge.FAILED)
        calls = dict(checks["stub_calls_equal"],
                     BUFFER={"state": "BUFFER", "device": 42, "stub": 42, "first_difference": 12})
        self.assertEqual(judge.pixel_exact(states, proof, "#1380", dict(checks, stub_calls_equal=calls))[0],
                         judge.FAILED)

    def test_1377_and_1380_need_every_pixel_equal_including_known_shifts(self):
        states, proof, checks = self.screen_evidence()
        state = "SCENES bank 1"
        shifted = {"box": [0, 9, 0, 17], "pixels": 9, "known": "#1380"}
        states[state] = {"explained_pixels": 12, "unexplained": [shifted], "flagged": []}
        verdict, what = judge.pixel_exact(states, proof, "#1380", checks)
        self.assertEqual(verdict, judge.FAILED)
        self.assertIn("SCENES bank 1: 12 pixels a known shift explains, 1 region (#1380)", what)


class LateStarts(unittest.TestCase):
    def setUp(self):
        inside_window(self)  # these steps' stand-ins run inside the set-aside window (#1792)

    def test_1752_readable_console_fault_survives_the_other_listeners_stop_error(self):
        from unittest.mock import Mock, patch
        import rejudge
        import rig as rigmod

        capture = self.primed_run()
        rows = {(trial["mode"], trial["kind"]): trial for trial in capture["trials"]}
        crash = "Segmentation fault in controlled observation"
        notice = "strata: loaded late reader controls"
        for message, error, missing, expected in (
                (notice, None, False, judge.PASSED),
                (crash, None, False, judge.FAILED),
                (notice, TimeoutError("stop timed out"), False, judge.NOT_YET),
                (crash, TimeoutError("stop timed out"), False, judge.FAILED),
                (notice, KeyboardInterrupt("stop interrupted"), True, judge.NOT_YET),
                (crash, KeyboardInterrupt("stop interrupted"), True, judge.FAILED)):
            with self.subTest(message=message, error=error, missing=missing), tempfile.TemporaryDirectory() as folder:
                rig = rigmod.Rig("offline", folder, results_path=os.path.join(folder, "RESULTS.md"))
                listeners = []

                def listen(section):
                    rig.console_start = time.time() - 1
                    for name, port in (("matron", norns.LUA_PORT), ("sclang", norns.SC_PORT)):
                        path = rig.evidence_path(section, name + ".txt")
                        listener = Mock(port=port, path=path)
                        listeners.append(listener)
                        if missing and name == "sclang":
                            listener.stop.side_effect = [error, TimeoutError("retry timed out")]
                            continue
                        with open(path, "w") as log:
                            log.write(f"{rig.console_start - 1:.9f} rig-console: listening to offline:{port}\n")
                            if name == "matron":
                                log.write(f"{rig.console_start + .1:.9f} {message}\n")

                        def stop(current=listener):
                            if error and current.port == norns.SC_PORT and current.stop.call_count == 1:
                                raise error
                            with open(current.path, "a") as log:
                                log.write(f"{time.time():.9f} rig-console: drained\n"
                                          f"{time.time():.9f} rig-console: stopped\n")
                        listener.stop.side_effect = stop
                    rig.listeners = listeners.copy()

                end, controls = Mock(), Mock()
                with patch.multiple(rig.device, lua_value=lambda e: "8" if "late_reader_slot" in e else "true",
                                    send=Mock(), ssh=Mock()), patch.multiple(section4, begin=Mock(return_value={}),
                                    end=end, voice_plain=Mock()), patch.multiple(late, probe_signal=Mock(),
                                    saved_params=lambda *_: {}, apply_probe_controls=controls,
                                    load_trial=lambda r, mode, kind, *_: rows[mode, kind]), \
                        patch.multiple(rig, listen=listen, this_run=lambda: capture["run"]):
                    if error:
                        with self.assertRaises(type(error)) as caught:
                            late.late_load_start(rig)
                        self.assertIs(caught.exception, error)
                    else:
                        self.assertEqual(late.late_load_start(rig), 0)
                end.assert_called_once()
                self.assertEqual(controls.call_count, 2)
                self.assertEqual([listener.stop.call_count for listener in listeners], [1, 2 if error else 1])
                self.assertEqual(rig.listeners, listeners[1:] if missing else [])
                out = rig.read_json("late/late-load-start.json", {})
                self.assertCountEqual(out["trials"], capture["trials"])
                self.assertEqual(out.get("faults"), [["matron.txt", "crash", crash]] if message == crash else [])
                self.assertEqual("console_error" in out, bool(error))
                window, = out["console_coverage"]
                self.assertEqual(window["matron"], "observed")
                if missing:
                    self.assertIn("unreadable", window["sclang"])
                else:
                    self.assertEqual(window["sclang"], "observed")
                self.assertEqual(rig.read_json("verdicts.json", {})["#1379"]["verdict"], expected)
                rejudge.rejudge(rig, ["#1379"])
                self.assertEqual(rig.read_json("verdicts.json", {})["#1379"]["verdict"], expected)

    def test_1731_both_listener_stop_errors_survive_in_the_late_reader_evidence(self):
        from unittest.mock import Mock, patch
        import rejudge
        import rig as rigmod

        replay = next(run for item, _, run in rejudge.ENTRIES if item == "#1379")
        capture = self.primed_run()
        trials = {(t["mode"], t["kind"]): t for t in capture["trials"]}
        trials["wrap", "empty"]["audio"]["tail_db"] = -20
        for interrupted in (False, True):
            for persistent in (False, True):
                with self.subTest(interrupted=interrupted, persistent=persistent), tempfile.TemporaryDirectory() as folder:
                    rig = rigmod.Rig("unconnected", folder, results_path=os.path.join(folder, "RESULTS.md"))
                    operator = KeyboardInterrupt("operator stopped")
                    matron = Mock(path=os.path.join(folder, "matron.txt"), port=norns.LUA_PORT)
                    sclang = Mock(path=os.path.join(folder, "sclang.txt"), port=norns.SC_PORT)
                    first = TimeoutError("matron timed out")
                    matron.stop.side_effect = [first, None]
                    sclang.stop.side_effect = [TimeoutError("sclang timed out"),
                                               TimeoutError("sclang retry failed") if persistent else None]

                    verdict = Mock()

                    def listen(_section):
                        rig.listeners = [matron, sclang]

                    def acquire(_rig, mode, kind, *_args):
                        if interrupted and kind == "held":
                            raise operator
                        return trials[mode, kind]

                    with patch.multiple(rig.device, lua_value=lambda e: "8" if "late_reader_slot" in e else "true",
                                        ssh=Mock(), send=Mock()), patch.multiple(section4, begin=Mock(return_value={}),
                                        end=Mock(), voice_plain=Mock()), patch.multiple(late, saved_params=lambda *_: {},
                                        apply_probe_controls=Mock(), probe_signal=Mock(), load_trial=acquire), \
                            patch.multiple(rig, listen=listen, this_run=lambda: capture["run"], verdict=verdict):
                        with self.assertRaises(type(operator if interrupted else first)) as caught:
                            late.late_load_start(rig)
                    self.assertIs(caught.exception, operator if interrupted else first)
                    self.assertEqual([matron.stop.call_count, sclang.stop.call_count], [2, 2])
                    self.assertEqual(rig.listeners, [sclang] if persistent else [])
                    out = rig.read_json("late/late-load-start.json", {})
                    self.assertEqual(out["consoles"], [matron.path, sclang.path])
                    result, detail = replay(None, out)
                    self.assertEqual(result, judge.FAILED, detail)
                    self.assertEqual(verdict.call_args.args[1:3], (result, detail))
                    for message in ("matron timed out", "sclang timed out"):
                        self.assertIn(message, out["console_error"])
                        self.assertIn(message, detail)
                    self.assertEqual("sclang retry failed" in out["console_error"], persistent)

    def test_1724_first_error_and_completed_trials_survive_cleanup_and_retry(self):
        from unittest.mock import Mock, patch
        import rejudge
        import rig as rigmod

        replay = next(run for item, _, run in rejudge.ENTRIES if item == "#1379")
        capture = self.primed_run()
        rows = {(t["mode"], t["kind"]): t for t in capture["trials"]}
        for action in (KeyboardInterrupt("operator stopped"), OSError("recorder failed"), None):
            for restore in (None, KeyboardInterrupt(), OSError("restore failed")):
                for console in (None, OSError("console failed")):
                    with self.subTest(action=action, restore=restore, console=console), tempfile.TemporaryDirectory() as folder:
                        rig = rigmod.Rig("unconnected", folder, results_path=os.path.join(folder, "RESULTS.md"))
                        failures = {"action": action, "console": console}
                        def quiet(out, *, preserve_faults):
                            out["console_coverage"] = capture["console_coverage"]
                            if failures["console"]:
                                raise failures["console"]
                            return [], []
                        def acquire(_rig, mode, kind, *args):
                            if failures["action"] and kind == "held":
                                raise failures["action"]
                            return rows[mode, kind]
                        controls = Mock()
                        end = Mock(side_effect=restore)
                        with patch.multiple(rig.device, lua_value=lambda e: "8" if "late_reader_slot" in e else "true",
                                            ssh=Mock(), send=Mock()), patch.multiple(section4, begin=Mock(return_value={}),
                                            end=end, voice_plain=Mock()), patch.multiple(late, probe_signal=Mock(),
                                            saved_params=lambda *_: {}, apply_probe_controls=controls, load_trial=acquire), \
                                patch.multiple(rig, listen=Mock(), quiet=quiet, this_run=lambda: capture["run"], verdict=Mock()):
                            first = action or restore or console
                            if first:
                                with self.assertRaises(type(first)) as caught:
                                    late.late_load_start(rig)
                                self.assertIs(caught.exception, first)
                            else:
                                self.assertEqual(late.late_load_start(rig), 0)
                            saved = rig.read_json("late/late-load-start.json", {})
                            self.assertEqual(len(saved["trials"]), 1 if action else 6)
                            for key, exc in (("action_error", action), ("restore_error", restore), ("console_error", console)):
                                if exc:
                                    self.assertIn(str(exc) or type(exc).__name__, saved[key])
                                else:
                                    self.assertNotIn(key, saved)
                            result, detail = replay(None, saved)
                            self.assertEqual(result, judge.NOT_YET if first else judge.PASSED, detail)
                            self.assertEqual(rig.verdict.call_args.args[1:3], (result, detail))
                            end.assert_called_once()
                            self.assertEqual(controls.call_count, 2)
                            if first:
                                failures.update(action=None, console=None)
                                end.side_effect = None
                                self.assertEqual(late.late_load_start(rig), 0)
                                retry = rig.read_json("late/late-load-start.json", {})
                                self.assertEqual(replay(None, retry)[0], judge.PASSED)
                                self.assertFalse(any(k.endswith("_error") for k in retry))

    def test_1724_trial_interrupt_survives_observer_and_recorder_teardown(self):
        from unittest.mock import Mock, patch

        rig = Mock()
        interrupted = KeyboardInterrupt("interrupted while sampling")
        rig.device.lua.side_effect = OSError("matron stop lost")
        rig.device.sc.side_effect = OSError("sclang stop lost")
        rig.record_finish.side_effect = OSError("transfer failed")
        with patch.object(late, "wait_status", return_value=1), patch.object(late.time, "sleep"), \
                patch.object(late, "start_trace", side_effect=interrupted):
            with self.assertRaises(KeyboardInterrupt) as caught:
                late.load_trial(rig, "wrap", "empty", "/source.wav")
        self.assertIs(caught.exception, interrupted)
        rig.device.lua.assert_called_once()
        rig.device.sc.assert_called_once()
        rig.record_finish.assert_called_once()

    def test_1724_a_fetched_trial_is_measured_after_observer_or_recorder_cleanup_fails(self):
        from unittest.mock import Mock, patch

        for failure in ("stop", "after fetch"):
            with self.subTest(failure=failure):
                rig = Mock()
                captured = {}
                rig.record_start.return_value = captured
                cleanup_error = OSError(failure)
                def finish(*args, **kwargs):
                    captured["fetched_wav"] = "take.wav"
                    if failure == "after fetch":
                        raise cleanup_error
                    return "take.wav", None
                rig.record_finish.side_effect = finish
                if failure == "stop":
                    rig.device.lua.side_effect = cleanup_error
                errors = late.LateErrors({})
                with patch.object(late, "wait_status", return_value=1), patch.object(late.time, "sleep"), \
                        patch.object(late, "start_trace", return_value=False), \
                        patch.object(wm, "read_wav", return_value=(48000, [])) as read:
                    trial = late.load_trial(rig, "wrap", "empty", "/source.wav", errors)
                read.assert_called_once_with("take.wav")
                self.assertEqual(trial["audio"]["wav"], trial["wav"])
                self.assertIs(errors.first, cleanup_error)

    def test_1751_a_refused_gap_preserves_an_independently_measured_empty_tail(self):
        from unittest.mock import Mock, patch
        import rejudge
        import rig as rigmod

        out = self.primed_run()
        gap = next(t for t in out["trials"] if (t["mode"], t["kind"]) == ("one shot", "gap"))
        empty = next(t for t in out["trials"] if t["kind"] == "empty")
        with patch.object(late, "wait_status", return_value=None):
            refused = late.load_trial(Mock(), "one shot", "gap", "/tmp/unused.wav")
        self.assertEqual(refused["reason"], "slot never read empty")
        out["trials"][out["trials"].index(gap)] = refused

        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline", folder, results_path=os.path.join(folder, "RESULTS.md"))
            for tail, expected in ((-110, judge.NOT_YET), (-20, judge.FAILED)):
                empty["audio"]["tail_db"] = tail
                for trials in (out["trials"], list(reversed(out["trials"]))):
                    with self.subTest(tail=tail, first=trials[0]["token"]):
                        observed = dict(out, trials=trials)
                        status, detail = judge.late_load_start(observed)
                        self.assertEqual(status, expected, detail)
                        rig.save_json("late", "late-load-start", observed)
                        rejudge.rejudge(rig, ["#1379"])
                        row = rig.read_json("verdicts.json", {})["#1379"]
                        self.assertEqual(row["verdict"], expected, row)
                        if expected == judge.FAILED:
                            self.assertIn("wrap empty", detail)

    def test_1724_an_interrupted_run_keeps_a_measured_trial_failure(self):
        out = self.primed_run()
        empty = next(t for t in out["trials"] if t["kind"] == "empty")
        empty["audio"]["tail_db"] = -20
        out["action_error"] = "KeyboardInterrupt"
        for trials in ([empty], [{"mode": "one shot", "kind": "held", "token": "unread"}, empty]):
            with self.subTest(trials=len(trials)):
                out["trials"] = trials
                status, detail = judge.late_load_start(out)
                self.assertEqual(status, judge.FAILED, detail)
                self.assertIn("tail", detail)
                self.assertIn("KeyboardInterrupt", detail)

    def test_1724_ambiguous_trial_cannot_establish_or_hide_an_independent_failure(self):
        out = self.primed_run()
        out["action_error"] = "KeyboardInterrupt"
        empty = next(t for t in out["trials"] if t["kind"] == "empty")
        held = next(t for t in out["trials"] if t["kind"] == "held")
        empty["audio"]["tail_db"] = held["audio"]["tail_db"] = -20
        held["lua"]["start"][2] = 0.2
        for duplicate in ({"mode": "wrap", "kind": "empty", "token": "another"},
                          {"mode": "wrap", "kind": "gap", "token": empty["token"]}):
            for pair in ([empty, duplicate], [duplicate, empty]):
                for independent in ([], [held]):
                    out["trials"] = pair + independent
                    with self.subTest(duplicate=duplicate, independent=bool(independent)):
                        status, detail = judge.late_load_start(out)
                        self.assertEqual(status, judge.FAILED if independent else judge.NOT_YET, detail)
                        self.assertNotIn("tail disagreed", detail)
                        if independent:
                            self.assertIn("one shot held", detail)

    def test_1535_the_sample_payload_reaches_the_sclang_osc_port(self):
        import subprocess

        program = '''
local now, packets = 100, {}
local S = {buffer_polls = {state = {callback = function() end}},
  buffers = {[8] = {seconds = 0, loads_sent = 0}}, voices = {{active = false}},
  lib = {scan = {waiting = function() return true end},
    playheads = {phase = function() return 0 end, finished = function() return false end}}}
rig = {state = function() return S end, late_reader_slot = function() return 8 end}
util = {time = function() return now end}
clock = {run = function(f) f() end, sleep = function(t) now = now + t end}
params = {get = function(_, key) return key == "v1_source" and 9 or 1 end}
function toggle_voice(v) S.voices[v].active = true end
local function native_send_crone(path, ignored, args)
  packets[#packets + 1] = {path, args} -- matron's binding uses its third argument
end
osc = {
  send_crone = function(path, args) native_send_crone(path, args) end,
  send = function(to, path, args)
    assert(to[1] == "127.0.0.1" and to[2] == 57120, "sclang loopback destination")
    packets[#packets + 1] = {path, args}
  end,
}
assert(loadfile("test/device/late_start.lua"))("this-trial", "empty", "unused", {0.25, 0.75, 1.25, 1.75, 2.35, 2.8})
assert(#packets == 6 and #rig.late_reader.result.samples == 6, "six samples and messages")
for i, packet in ipairs(packets) do
  local path, args = packet[1], packet[2]
  assert(path == "/strataRigLateSample" and args and args[1] == "this-trial" and args[2] == i,
    "missing or mismatched OSC sample payload " .. i)
end
'''
        executable = shutil.which("lua") or shutil.which("luajit")
        if not executable:
            self.skipTest("Lua is not available")
        run = subprocess.run([executable, "-"], input=program, text=True, capture_output=True,
                             cwd=os.path.join(HERE, "..", ".."), timeout=10)
        self.assertEqual(run.returncode, 0, run.stderr)

    @unittest.skipUnless(shutil.which("lua"), "the drift control needs Lua")
    def test_1536_the_late_step_stops_voice_drift_and_restores_its_controls(self):
        import subprocess
        from unittest.mock import Mock, patch
        import section4

        for locked in ("false", "true"):
            with self.subTest(original_lock=locked):
                rig = Mock()
                rig.device.lua_value.side_effect = lambda expr: (
                    "8" if "late_reader_slot" in expr else locked if "locked" in expr else
                    "0.8" if "master_density" in expr else "1")
                rig.this_run.return_value = {"commit": "test", "date": "2026-12-03"}
                rig.quiet.return_value = ([], [])
                with patch.object(section4, "begin", return_value={}), patch.object(section4, "end"), \
                        patch.object(section4, "voice_plain"), patch.object(late, "probe_signal"), \
                        patch.object(late, "load_trial", side_effect=KeyboardInterrupt):
                    with self.assertRaises(KeyboardInterrupt):
                        late.late_load_start(rig)
                chunks = [call.args[0] for call in rig.report.call_args_list]
                initial_values = ("params:set('master_density',0.8); params:set('scatter',1); "
                                  "params:set('strata_lfo1',1); params:set('matrix_1',1)")
                program = '''
arg[0] = "test/late_drift_test.lua"
package.path = "test/?.lua;" .. package.path
local h = require("helpers")
local context = h.load_strata()
h.finish_startup(context)
local rig = dofile("test/device/driver.lua")
local S = rig.state()
S.lib.engine_sync.set_locked(1, %s)
%s
params:set("v1_source", 9)
params:set("v1_grain_pitch", 1)
params:set("v1_buf_pos", 0.2)
assert(S.voices[1].active)
local function verify()
  %s
  for i = 1, 20 do drift_update() end
  assert(params:get("v1_grain_pitch") == 1 and params:get("v1_buf_pos") == 0.2, "fixture voice drifted")
  assert(params:get("strata_lfo1") == 0 and params:get("matrix_1") == 0 and params:get("scatter") == 0,
    "fixture modulation is enabled")
  %s
  assert(S.locked[1] == %s, "original voice lock was not restored")
  assert(params:get("master_density") == 0.8 and params:get("strata_lfo1") == 1
    and params:get("matrix_1") == 1 and params:get("scatter") == 1, "original modulation was not restored")
end
local ok, err = pcall(verify)
h.remove_tree(h.data_root)
assert(ok, err)
''' % (locked, initial_values, chunks[0], "\n".join(chunks[1:]), locked)
                run = subprocess.run(["lua", "-"], cwd=os.path.join(HERE, "..", ".."), input=program,
                                     text=True, capture_output=True, timeout=25, env=screens.lua_environment())
                self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
                events = [call for call in rig.mock_calls if call[0] in ("report", "save_json")]
                self.assertEqual(events[0][0], "save_json", "the receipt must precede the first control change")
                section, name, receipt = events[0].args
                self.assertEqual((section, name), ("late", "late-control-originals"))
                self.assertEqual(receipt["locked"], locked == "true")
                self.assertEqual(receipt["parameters"]["master_density"], 0.8)
                self.assertEqual(set(receipt["parameters"]), set(late.PROBE_CONTROLS))

    @unittest.skipUnless(shutil.which("lua"), "the late-reader restore needs Lua")
    def test_1671_late_reader_restores_displayed_values_and_drift_centers(self):
        import subprocess
        from unittest.mock import Mock, patch

        for interrupted in (False, True):
            with self.subTest(interrupted=interrupted):
                rig, chunks = Mock(), []
                rig.device.lua_value.side_effect = lambda expr: (
                    "8" if "late_reader_slot" in expr else "false" if "locked" in expr else "1")
                rig.quiet.return_value = ([], [])

                def send(chunk, **kwargs):
                    chunks.append(chunk)
                    return kwargs["until"] + " 230"

                def report(chunk, label):
                    if label.startswith("offset-cleanup-"):
                        return {"slot": "empty", "samples": "true"}
                    chunks.append(chunk)

                rig.device.lua.side_effect = send
                rig.report.side_effect = report
                with patch.object(norns, "keep_files", return_value=[]), patch.object(norns, "put_back_files"), \
                        patch.object(norns, "file_workload_phase"), \
                        patch.object(late, "probe_signal"), patch.object(late, "load_trial", return_value={},
                                   side_effect=KeyboardInterrupt if interrupted else None), \
                        patch.object(judge, "late_load_start", return_value=("NOT YET", "")):
                    if interrupted:
                        with self.assertRaises(KeyboardInterrupt):
                            late.late_load_start(rig)
                    else:
                        late.late_load_start(rig)

                program = """
arg[0] = "test/late_center_test.lua"
package.path = "test/?.lua;" .. package.path
local h = require("helpers")
h.finish_startup(h.load_strata())
local rig = dofile("test/device/driver.lua")
local S = rig.state()
local function verify()
  assert(S.voices[1].active)
  for _, v in ipairs({1, 7}) do
    local id = "v" .. v .. "_"
    params:set(id .. "grain_pitch", 1.25 + v / 100)
    params:set(id .. "buf_pos", 0.25 + v / 100)
    set_drifted_param(id .. "grain_pitch", 1.24)
    set_drifted_param(id .. "buf_pos", 0.26)
  end
  %s
  for _, v in ipairs({1, 7}) do
    local id = "v" .. v .. "_"
    h.assert_near(params:get(id .. "grain_pitch"), 1.24, 1e-8)
    h.assert_near(params:get(id .. "buf_pos"), 0.26, 1e-8)
    h.assert_near(S.grain_pitch_base[v], 1.25 + v / 100, 1e-8)
    h.assert_near(S.buf_pos_base[v], 0.25 + v / 100, 1e-8)
  end
end
local ok, err = pcall(verify)
h.remove_tree(h.data_root)
assert(ok, err)
""" % "\n".join("do " + chunk + " end" for chunk in chunks)
                run = subprocess.run(["lua", "-"], cwd=os.path.join(HERE, "..", ".."), input=program,
                                     text=True, capture_output=True, timeout=25, env=screens.lua_environment())
                self.assertEqual(run.returncode, 0, run.stderr)

    """#1379 and #1382 (late.py): a voice started on a loading slot, and a take the engine starts late."""

    def trial(self, **change):
        trial = {"mode": "wrap", "status_at_start": "loading", "length_s": 16.0, "after_db": -31.0, "silent": False}
        trial.update(change)
        return trial

    def test_1379_passes_when_each_voice_started_on_a_loading_slot_sounds_once_the_length_arrives(self):
        proof = {"after_db": -140.0}
        verdict, what = judge.late_load_start({"trials": [self.trial(), self.trial(mode="one shot")], "proof": proof})
        # what was measured is a late start sounding, not #1379's acceptance (review finding 8): NOT YET
        self.assertEqual(verdict, "NOT YET")
        self.assertIn("measured: a late start sounds", what)
        self.assertIn("not measured: the issue's window", what)
        self.assertIn("one shot: started while the slot read loading, -31.0 dB after the length arrived", what)
        self.assertIn("a voice on a slot left empty measured -140.0 dB", what)
        # each mode's control: the same voice started once its slot had loaded; a late start far quieter fails
        controls = [self.trial(status_at_start="loaded", control=True, after_db=-26.0),
                    self.trial(mode="one shot", status_at_start="loaded", control=True, after_db=-27.0)]
        verdict, what = judge.late_load_start({"trials": [self.trial(), self.trial(mode="one shot")] + controls,
                                               "proof": proof})
        self.assertEqual(verdict, "NOT YET")
        self.assertIn("one shot started once loaded: -27.0 dB", what)
        verdict, what = judge.late_load_start({"trials": [self.trial(), self.trial(mode="one shot", after_db=-54.0)]
                                               + controls, "proof": proof})
        self.assertEqual(verdict, "FAILED")
        self.assertIn("one shot: 27.0 dB under the same voice started once its slot had loaded", what)
        forced = [self.trial(status_at_start="zeroed", window="zero report"),
                  self.trial(mode="one shot", status_at_start="zeroed", window="zero report", ran_out=True)]
        verdict, what = judge.late_load_start({"trials": forced, "proof": proof, "scan_matches": True})
        self.assertEqual(verdict, "NOT YET", what)
        # anything sounding before the voice starts spoils the trial
        verdict, what = judge.late_load_start({"trials": [self.trial(before_db=-30.0)], "proof": proof})
        self.assertEqual(verdict, "FAILED")
        self.assertIn("wrap: something sounded before the voice started (-30.0 dB)", what)
        # the measure is blind when a voice on a slot that never loads measures as sound
        verdict, what = judge.late_load_start({"trials": [self.trial()], "proof": {"after_db": -20.0}})
        self.assertEqual(verdict, "FAILED")
        self.assertIn("blind", what)
        self.assertEqual(judge.late_load_start({"trials": [self.trial(silent=True, after_db=-140.0)], "proof": proof})[0], "FAILED")
        # a slot that had its length already: the timing was not forced
        verdict, what = judge.late_load_start({"trials": [self.trial(status_at_start="loaded")], "proof": proof})
        self.assertEqual(verdict, "NOT DONE")
        self.assertIn("not forced", what)

    def observed_trial(self, mode, kind):
        token = mode.replace(" ", "-") + "-" + kind
        gap = kind == "gap"
        empty = kind == "empty"
        seconds = 0 if empty else 2
        frames = seconds * 48000
        engine_reader = 2025
        phases = [0.125, 0.375, 0.625, 0.875, 1.175, 1.4]
        times = [0.25, 0.75, 1.25, 1.75, 2.35, 2.8]
        one_shot = mode == "one shot"
        lua = {"token": token, "start": [10.01, 0 if gap or empty else seconds, 0, gap or empty, 4, 9, 3 if one_shot else 1]}
        if gap:
            lua.update(zero=[10.0, 43000], length=[10.11, 43002, 0.0])
        elif not empty:
            lua["length"] = [10.01, 43002, 0.0]
        engine = {"token": token,
                  "start": [70.0, 4, 0 if gap or empty else frames, engine_reader, 8, 2 if one_shot else 0, 1, 0, 100, 1]}
        if kind == "held":
            engine["held"] = [70.06, engine_reader]
        marks = [3.0]
        audio = {"wav": "late/" + token + ".wav", "before_db": -110.0, "frequencies_hz": [],
                 "tail_db": -110.0 if empty or one_shot and kind != "held" else -32.0}
        lua["samples"], engine["samples"], audio["samples"] = [], [], []
        for i, (time, phase) in enumerate(zip(times, phases), 1):
            finished = one_shot and not empty and phase > 1
            if not one_shot: phase %= 1
            lua["samples"].append([i, lua.get("length", [10.01])[0] + time, 0 if empty else phase,
                                   finished, seconds])
            engine["samples"].append([i, 70.0 + time + (0.1 if gap else 0), frames, 48000, engine_reader])
            marks.append(3.0 + time + (0.1 if gap else 0))
            audible = not empty and (not finished or kind == "held")
            tone = (0 if kind == "held" else int(phase * 4)) if audible else None
            audio["samples"].append([i, -32.0 if audible else -110.0, tone])
            audio["frequencies_hz"].append((400, 700, 1100, 1500)[tone] if audible else None)
        audio["marks_s"] = marks
        if kind == "held":
            audio.update(sample_rate_hz=48000, window_levels_db=[-32.0] * 53)
        return {"token": token, "mode": mode, "kind": kind, "lua": lua, "engine": engine, "audio": audio}

    def observed_run(self):
        return {"schema": 2, "faults": [], "run": {"commit": "a" * 40, "date": "2026-12-03 12:00"},
                "console_coverage": [{"start": 10., "end": 20., "matron": "observed", "sclang": "observed"}],
                "source_wav": "late/late-reader-signal-test.wav", "trials": [self.observed_trial(mode, kind)
                           for mode, kind in (("wrap", "gap"), ("one shot", "gap"), ("wrap", "loaded"),
                                              ("one shot", "loaded"), ("one shot", "held"), ("wrap", "empty"))]}

    def test_1590_late_reader_keeps_classified_console_faults_live_and_in_rejudge(self):
        import rejudge

        rule = next(run for item, _, run in rejudge.ENTRIES if item == "#1379")
        for build in (self.observed_run, self.primed_run):
            for lines, result, detail in (
                    ([], "PASSED", "console faults: none"),
                    (["1.11 alloc failed, increase server memory allocation"], "FAILED", "alloc failed"),
                    (["lua: /home/we/norns/lua/core/clock.lua:62: bad argument #1 to 'resume' (thread expected)"],
                     "PASSED", "#1384")):
                out = build()
                out["faults"] = [["sclang.txt", kind, line] for kind, line in consoles.scan(lines)]
                for outcome, summary in (judge.late_load_start(out), rule(None, out)):
                    with self.subTest(schema=out["schema"], lines=lines):
                        self.assertEqual(outcome, result)
                        self.assertIn(detail, summary)

    def test_1590_a_late_reader_without_console_coverage_never_reports_clean(self):
        for missing in ("faults", "console_coverage"):
            out = self.observed_run()
            del out[missing]
            verdict, detail = judge.late_load_start(out)
            self.assertEqual(verdict, "NOT YET")
            self.assertNotIn("console faults: none", detail)

    def test_1589_a_full_registry_refuses_before_preparing_or_clearing_the_slot(self):
        from unittest.mock import Mock, patch
        import section4

        rig = Mock()
        rig.device.lua_value.return_value = "no room for the late reader's sample"
        rig.quiet.return_value = ([], [])
        with patch.object(section4, "begin") as begin, patch.object(section4, "end") as end:
            with self.assertRaisesRegex(norns.RigError, "no room"):
                late.late_load_start(rig)
        begin.assert_not_called()
        end.assert_not_called()
        rig.report.assert_not_called()
        self.assertIn("no room", rig.save_json.call_args.args[2]["refused"])

    def test_1537_both_gap_trials_prime_a_separate_muted_reader_before_arming(self):
        from unittest.mock import Mock, patch

        for mode in ("wrap", "one shot"):
            with self.subTest(mode=mode):
                actions = []
                rig = Mock()
                rig.report.side_effect = lambda text, _: actions.append(text)
                rig.record_finish.return_value = ("unused.wav", None)

                def wait(_rig, states, _limit):
                    actions.append(states[0])
                    return 1.0

                def arm(_rig, _token, _kind):
                    actions.append("armed")
                    return False

                remote = "/tmp/disposable source.wav"
                with patch.object(late, "wait_status", side_effect=wait), \
                        patch.object(late, "start_trace", side_effect=arm), \
                        patch.object(late.time, "sleep"), \
                        patch.object(late.wavmeasure, "read_wav", side_effect=FileNotFoundError):
                    late.load_trial(rig, mode, "gap", remote)
                self.assertEqual(actions[1], "empty")
                self.assertIn('load_buffer(8, "/tmp/disposable source.wav")', actions[2])
                self.assertEqual(actions[3], "loaded")
                self.assertIn('params:set("v7_source", 9)', actions[4])
                self.assertIn('params:set("v7_mute", 1)', actions[4])
                self.assertIn("toggle_voice(7)", actions[4])
                self.assertEqual(actions[5], "armed")

    def primed_run(self):
        out = self.observed_run()
        out["schema"] = 3
        for trial in out["trials"][:2]:
            trial["engine"]["load"] = [69.97, 4, 96000, 0, 2026, 8, 1, 0]
            trial["audio"]["pre_roll_db"] = [-110.0, -110.0]
        return out

    def test_1537_current_evidence_requires_the_muted_reader_and_first_start_in_the_gap(self):
        result, detail = judge.late_load_start(self.primed_run())
        self.assertEqual(result, "PASSED", detail)
        for problem in (None, [70.01, 4, 96000, 0, 2026, 8, 1, 0],
                        [69.97, 3, 96000, 0, 2026, 8, 1, 0], [69.97, 4, 0, 0, 2026, 8, 1, 0],
                        [69.97, 4, 96000, 96000, 2026, 8, 1, 0], [69.97, 4, 96000, 0, 0, 8, 1, 0],
                        [69.97, 4, 96000, 0, 2026, 7, 1, 0], [69.97, 4, 96000, 0, 2026, 8, 0, 0],
                        [69.97, 4, 96000, 0, 2026, 8, 1, 2030], [69.97, 4, 96000, 0, 2025, 8, 1, 0]):
            with self.subTest(load=problem):
                out = self.primed_run()
                out["trials"][1]["engine"]["load"] = problem
                self.assertEqual(judge.late_load_start(out)[0], "NOT YET")
        audible = self.primed_run()
        audible["trials"][0]["audio"]["before_db"] = -30.0
        audible["trials"][0]["audio"]["pre_roll_db"][0] = -30.0
        result, detail = judge.late_load_start(audible)
        self.assertEqual(result, "NOT YET", detail)
        self.assertIn("not silent", detail)

    def test_1537_a_right_only_preroll_leak_cannot_pass_the_gap_trial(self):
        from array import array

        out = self.primed_run()
        trial = out["trials"][0]
        rate = 48000
        left, right = (array("f", [0.0]) * (rate * 7) for _ in range(2))
        marks = [round(time * rate) for time in trial["audio"]["marks_s"]]
        for mark in marks:
            right[mark] = 0.8
        for mark, frequency in zip(marks[1:], trial["audio"]["frequencies_hz"]):
            left[mark:mark + rate // 10] = array("f", (0.035 * math.sin(math.tau * frequency * i / rate)
                                                       for i in range(rate // 10)))
        wav = trial["audio"]["wav"]
        trial["audio"] = late.wave_rows(rate, [left, right], wav)
        self.assertEqual(judge.late_load_start(out)[0], "PASSED")
        for start, end in ((rate // 4, rate // 4 + rate // 50), (marks[0] - rate // 50, marks[0])):
            with self.subTest(leak_start=start):
                right[start:end] = array("f", (0.06 * math.sin(math.tau * 400 * i / rate) for i in range(end - start)))
                trial["audio"] = late.wave_rows(rate, [left, right], wav)
                result, detail = judge.late_load_start(out)
                self.assertEqual(result, "NOT YET", detail)
                self.assertIn("not silent", detail)
                right[start:end] = array("f", [0.0]) * (end - start)
        trial["audio"] = late.wave_rows(rate, [left, right], wav)
        del trial["audio"]["pre_roll_db"]
        self.assertEqual(judge.late_load_start(out)[0], "NOT YET")

    def test_1537_an_audible_200_ms_reading_disqualifies_a_primed_gap(self):
        out = self.primed_run()
        audio = out["trials"][0]["audio"]
        audio["before_db"] = -69.295
        audio["pre_roll_db"] = [-70.265, -150.0]
        result, detail = judge.late_load_start(out)
        self.assertEqual(result, "NOT YET", detail)
        self.assertIn("not silent", detail)

        out["schema"] = 2
        result, detail = judge.late_load_start(out)
        self.assertEqual(result, "FAILED", detail)
        self.assertIn("pre-roll was audible", detail)

    def test_1379_requires_measured_phase_end_and_a_broken_control(self):
        out = self.observed_run()
        verdict, what = judge.late_load_start(out)
        self.assertEqual(verdict, "PASSED", what)
        out["trials"][1]["audio"]["samples"][4] = [5, -30.0, 0]
        out["trials"][1]["audio"]["frequencies_hz"][4] = 400
        self.assertEqual(judge.late_load_start(out)[0], "FAILED")
        out = self.observed_run()
        out["trials"][0]["audio"]["samples"][1][2] = 3
        out["trials"][0]["audio"]["frequencies_hz"][1] = 1500
        self.assertEqual(judge.late_load_start(out)[0], "FAILED")

    def test_1470_a_complete_wrap_cannot_disappear_between_the_start_and_the_samples(self):
        def displace(trial, seconds):
            for row in trial["engine"]["samples"]:
                row[1] += seconds
            marks = trial["audio"]["marks_s"]
            marks[1:] = [t + seconds for t in marks[1:]]

        out = self.observed_run()
        displace(out["trials"][0], 0.035)  # the fixture already has a 100 ms observed load gap
        self.assertEqual(judge.late_load_start(out)[0], "PASSED")
        for delay in (2, 4):
            for trial_index in (0, 2):
                with self.subTest(delay=delay, trial=trial_index):
                    out = self.observed_run()
                    displace(out["trials"][trial_index], delay)
                    self.assertEqual(judge.late_load_start(out)[0], "NOT YET")

    def test_1471_the_held_reader_control_requires_healthy_lua_and_sustained_first_quarter_sound(self):
        def silence(trial):
            trial["audio"]["samples"][3] = [4, -150, None]
            trial["audio"]["frequencies_hz"][3] = None

        def moved(trial):
            trial["audio"]["samples"][0][2] = 1
            trial["audio"]["frequencies_hz"][0] = 700

        changes = (
            lambda t: t["lua"]["samples"][0].__setitem__(2, 0.03),
            lambda t: t["lua"]["samples"][5].__setitem__(3, False),
            lambda t: t["audio"].__setitem__("before_db", -25),
            lambda t: t["audio"].__setitem__("tail_db", -150),
            silence,
            moved,
        )
        for change in changes:
            with self.subTest(change=change):
                out = self.observed_run()
                change(out["trials"][4])
                verdict, detail = judge.late_load_start(out)
                self.assertEqual(verdict, "FAILED", detail)
        measured = self.observed_trial("one shot", "held")
        reason, result = judge.late_reader_measure(dict(measured, kind="loaded"))
        self.assertIsNone(reason)
        self.assertIn("engine tone and Lua phase disagreed at sample 2", result["problems"])
        self.assertIn("the engine was still audible at sample 6", result["problems"])
        out = self.observed_run()
        normal = out["trials"][3]["audio"]
        out["trials"][4]["audio"] = dict(normal, wav="late/one-shot-held.wav", sample_rate_hz=48000,
                                        window_levels_db=[-32.0] * 35 + [-110.0] * 18)
        self.assertEqual(judge.late_load_start(out)[0], "FAILED")

    def test_1471_six_audible_bursts_do_not_prove_a_continuously_held_reader(self):
        from array import array

        rate = 48000
        out = self.observed_run()
        trial = out["trials"][4]
        marks = [round(time * rate) for time in trial["audio"]["marks_s"]]
        stop = marks[-1] + rate // 10
        left, right, bursts = (array("f", [0.0]) * stop for _ in range(3))
        for mark in marks:
            right[mark] = 0.8
        for i in range(marks[0], stop):
            left[i] = 0.08 * math.sin(math.tau * 400 * i / rate)
        for mark in marks[1:]:
            end = mark + round(rate * 0.07)
            bursts[mark:end] = left[mark:end]
        path = trial["audio"]["wav"]
        trial["audio"] = late.wave_rows(rate, [left, right], path)
        self.assertEqual(judge.late_load_start(out)[0], "PASSED")
        trial["audio"] = late.wave_rows(rate, [bursts, right], path)
        self.assertGreater(trial["audio"]["tail_db"], judge.LATE_SILENT_DB)
        self.assertTrue(all(row[2] == 0 for row in trial["audio"]["samples"]))
        verdict, detail = judge.late_load_start(out)
        self.assertEqual(verdict, "FAILED", detail)
        self.assertIn("50 ms", detail)

    def test_1471_held_control_requires_complete_window_coverage(self):
        for windows in (None, [], [-32.0] * 52, [-32.0] * 52 + [float("nan")]):
            with self.subTest(windows=windows):
                out = self.observed_run()
                out["trials"][4]["audio"]["window_levels_db"] = windows
                self.assertEqual(judge.late_load_start(out)[0], "NOT YET")

    def test_1472_the_raw_frequency_must_support_the_reported_quarter(self):
        for frequencies in (None, [400] * 6, [400, float("nan"), 1100, 1500, 400, 700],
                            [400, 700, 1100, 1500, 400]):
            with self.subTest(frequencies=frequencies):
                out = self.observed_run()
                audio = out["trials"][0]["audio"]
                if frequencies is None:
                    del audio["frequencies_hz"]
                else:
                    audio["frequencies_hz"] = frequencies
                self.assertEqual(judge.late_load_start(out)[0], "NOT YET")
        out = self.observed_run()
        audio = out["trials"][0]["audio"]
        audio["frequencies_hz"] = [400] * 6
        for row in audio["samples"]:
            row[2] = 0
        self.assertEqual(judge.late_load_start(out)[0], "FAILED")

    def test_1473_listener_or_evidence_interruption_restores_the_workload(self):
        from unittest.mock import Mock, patch
        import section4

        for operation in ("listen", "evidence_path"):
            with self.subTest(operation=operation):
                rig = Mock()
                rig.device.lua_value.return_value = "8"
                rig.this_run.return_value = {"commit": "a", "date": "2026-12-03"}
                rig.quiet.return_value = ([], [])
                getattr(rig, operation).side_effect = KeyboardInterrupt
                with patch.object(section4, "begin", return_value={"files": {}}), patch.object(section4, "end") as end:
                    with self.assertRaises(KeyboardInterrupt):
                        late.late_load_start(rig)
                end.assert_called_once()
                self.assertEqual(end.call_args.args, (rig, {"files": {}}))
                self.assertTrue(callable(end.call_args.kwargs["finish_slot"]))
                rig.quiet.assert_called_once()
                rig.save_json.assert_called_once()

    def test_1479_partial_console_setup_stops_every_listener_it_acquired(self):
        from unittest.mock import Mock, patch
        import rig as rigmod

        files = tempfile.TemporaryDirectory()
        self.addCleanup(files.cleanup)
        rig = rigmod.Rig("device.invalid", files.name)
        matron, sclang = Mock(), Mock()
        matron.start.return_value = matron
        sclang.start.side_effect = KeyboardInterrupt
        with patch.object(consoles, "Listener", side_effect=[matron, sclang]):
            with self.assertRaises(KeyboardInterrupt):
                rigmod.Rig.listen(rig, "late")
        matron.stop.assert_called_once()
        sclang.stop.assert_called_once()
        self.assertFalse(rig.listeners)

    def test_1479_an_unstarted_console_listener_can_be_stopped(self):
        listener = consoles.Listener("device.invalid", 5555, "unused.txt")
        listener.stop()
        self.assertTrue(listener.stopped.is_set())

    def test_1474_unknown_schema_and_incomplete_historical_records_are_inconclusive(self):
        out = self.observed_run()
        del out["schema"]
        legacy = {"trials": [self.trial(silent=True, after_db=-150)], "proof": {"after_db": -110}}
        self.assertEqual(judge.late_load_start(legacy)[0], "FAILED")
        for unknown in (out, {}, {"schema": 99, **legacy}, {"trials": [self.trial(silent=True)]},
                        dict(self.observed_run(), run="missing"), dict(self.observed_run(), trials=1)):
            with self.subTest(schema=unknown.get("schema")):
                self.assertEqual(judge.late_load_start(unknown)[0], "NOT YET")
    def test_1379_rejects_nominal_or_unmatched_start_and_missing_data(self):
        changes = (
            lambda run: run["trials"][0]["engine"]["start"].__setitem__(2, 96000),
            lambda run: run["trials"][0]["lua"]["zero"].__setitem__(1, 34000),
            lambda run: run["trials"][0]["engine"]["samples"][1].__setitem__(4, 123),
            lambda run: run["trials"][0]["audio"]["marks_s"].__setitem__(1, 3.8),
            lambda run: run["trials"][0]["audio"].__setitem__("tail_db", float("nan")),
            lambda run: run["trials"][1]["lua"]["samples"].pop(),
            lambda run: run["trials"][3]["engine"]["start"].__setitem__(5, 0),
            lambda run: run["trials"][4]["engine"].pop("held"),
            lambda run: run["trials"].pop(),
            lambda run: run["run"].pop("commit"),
        )
        for change in changes:
            out = self.observed_run()
            change(out)
            self.assertEqual(judge.late_load_start(out)[0], "NOT YET")

    def test_the_wav_uses_independent_markers_to_find_tones_and_silence(self):
        import late
        import math
        from array import array

        rate = 48000
        marks = [1, 1.35, 1.85, 2.35, 2.85, 3.45, 3.9]
        left, right = (array("f", [0.0]) * rate * 5 for _ in range(2))
        for time in marks:
            right[round(time * rate)] = 0.8
        for time, hz in zip(marks[1:], (400, 700, 1100, 1500)):
            start = round(time * rate)
            length = rate // 10
            left[start:start + length] = array("f", (0.08 * math.sin(math.tau * hz * i / rate) for i in range(length)))
        audio = late.wave_rows(rate, [left, right], "late/test.wav")
        self.assertEqual([r[2] for r in audio["samples"]], [0, 1, 2, 3, None, None])
        self.assertLess(audio["tail_db"], judge.LATE_SILENT_DB)
        right[round(marks[3] * rate)] = 0
        self.assertFalse(late.wave_rows(rate, [left, right], "late/test.wav")["samples"])

    def test_the_trials_run_with_the_tour_and_the_patterns_stopped_then_put_back(self):
        sent = []

        fading = ["true", "true", "false"]  # a scene fade the tour started, still running: its end sets discrete keys

        class Device:
            def lua_value(self, expression):
                if expression == "rig.state().scene_transition_active == true":
                    return fading.pop(0)
                return {"rig.state().scene_sequencer_enabled == true": "true",
                        "rig.state().lib.sequencer.play_state()": "playing"}[expression]

        class Rig:
            device = Device()

            def report(self, text, kind):
                sent.append(text)

        kept = late.quiet_strata(Rig(), poll_s=0)
        self.assertEqual(kept, {"tour": True, "patterns": True})
        self.assertEqual(fading, [])
        self.assertIn('params:set("scene_sequencer_enabled", 0)', sent[0])
        self.assertIn("if rig.state().pattern_playing then pattern_toggle() end", sent[0])
        self.assertIn("rig.stop_all()", sent[-1])  # again once the fade has ended
        late.unquiet_strata(Rig(), kept)
        self.assertIn('params:set("scene_sequencer_enabled", 1)', sent[-1])
        self.assertIn("if not rig.state().pattern_playing then pattern_clock_start() end", sent[-1])
        sent.clear()
        late.unquiet_strata(Rig(), {"tour": False, "patterns": False})
        self.assertNotIn("scene_sequencer_enabled", " ".join(sent))
        self.assertNotIn("pattern_toggle", " ".join(sent))

    def timeline(self, *states):
        # (t, recording, status, seconds) from the send on
        return [{"t": t, "recording": rec, "status": status, "seconds": seconds} for t, rec, status, seconds in states]

    def test_1382_passes_when_a_settled_take_is_shown_recording_then_keeps_its_audio(self):
        late = {"blocked_s": 9.0, "duration_s": 1.0, "timeline": self.timeline(
            (0.2, True, "recording", 0.0), (6.5, False, "empty", 0.0), (9.4, True, "recording", 0.0),
            (11.0, False, "loaded", 1.0), (15.0, False, "loaded", 1.0))}
        control = {"blocked_s": 0.0, "duration_s": 1.0, "timeline": self.timeline(
            (0.2, True, "recording", 0.0), (2.0, False, "loaded", 1.0))}
        late["control"] = control
        verdict, what = judge.late_take(late)
        self.assertEqual(verdict, "PASSED")
        self.assertIn("settled at 6.5 s, shown recording at 9.4 s, loaded 1.0 s at 11.0 s", what)
        self.assertIn("without the hold the same take was never settled before its report", what)
        # a control that settles too: the hold is not what made the take late
        self.assertEqual(judge.late_take(dict(late, control=dict(late, control=None)))[0], "FAILED")
        never = dict(late, timeline=late["timeline"][:2] + [late["timeline"][1]])
        self.assertEqual(judge.late_take(never)[0], "FAILED")
        lost = dict(late, timeline=late["timeline"][:3] + [{"t": 11.0, "recording": False, "status": "empty",
                                                            "seconds": 0.0}])
        self.assertIn("did not keep its audio", judge.late_take(lost)[1])
        # the engine started in time (no settle before the report): the timing was not forced
        early = dict(late, timeline=self.timeline((0.2, True, "recording", 0.0), (2.0, False, "loaded", 1.0)))
        self.assertEqual(judge.late_take(early)[0], "NOT DONE")

    def test_1382_proves_the_hold_only_by_a_control_that_ended_loaded_with_audio(self):
        # #1382's control (sclang not held) must have started in time and ended loaded; an empty, missing,
        # unreadable or stuck control is no proof (#1802)
        late = {"blocked_s": 9.0, "duration_s": 1.0, "timeline": self.timeline(
            (0.2, True, "recording", 0.0), (6.5, False, "empty", 0.0), (9.4, True, "recording", 0.0),
            (11.0, False, "loaded", 1.0))}
        good = {"timeline": self.timeline((0.2, True, "recording", 0.0), (2.0, False, "loaded", 1.0))}
        self.assertEqual(judge.late_take(dict(late, control=good))[0], judge.PASSED)
        for control, reason in ((None, "no control"), ({}, "no timeline"), ({"timeline": []}, "no timeline"),
                                ({"error": "lua_value failed"}, "no timeline"), ("control", "no control"),
                                ({"timeline": [{"t": 0.2, "recording": True}]}, "unreadable"),
                                ({"timeline": [None]}, "unreadable")):
            with self.subTest(control=control):
                verdict, what = judge.late_take(dict(late, control=control))
                self.assertEqual(verdict, judge.NOT_YET, what)
                self.assertIn(reason, what)
        stuck = {"timeline": self.timeline(*[(t, True, "recording", 0.0) for t in range(10)])}
        lost = {"timeline": self.timeline((0.2, True, "recording", 0.0), (2.0, False, "empty", 0.0))}
        silent = {"timeline": self.timeline((0.2, True, "recording", 0.0), (2.0, False, "loaded", 0.0))}
        for control, reason in ((stuck, "never ended"), (lost, "did not end loaded with audio"),
                                (silent, "did not end loaded with audio")):
            with self.subTest(control=control):
                verdict, what = judge.late_take(dict(late, control=control))
                self.assertEqual(verdict, judge.FAILED, what)
                self.assertIn(reason, what)


class Section8(unittest.TestCase):
    def test_both_pi4_steps_are_registered_for_collection_and_offline_rejudgment(self):
        import rejudge
        for key, item, evidence in (("setup_slot_length", "8.11", "8/setup-slot-length.json"),
                                    ("file_start", "8.6", "8/file-start.json")):
            self.assertIs(sections.STEPS.get(key), getattr(section8, key))
            self.assertIn((item, evidence), [(i, path) for i, path, _ in rejudge.ENTRIES])

    def test_pixels_come_from_the_displayed_rows_even_if_another_row_is_lit(self):
        texts = [{"text": "running: high, 120 s", "y": 39}, {"text": "buffer length", "y": 25}]
        frame = [[0] * 128 for _ in range(64)]
        frame[24][111], frame[38][8], frame[54][0] = 12, 9, 8
        texts.append({"text": "120 s", "x": 118, "y": 25, "align": "right"})
        self.assertEqual(section8.setup_pixels(texts, frame, frame), {"visible": 2, "different": 0, "blanked_value_diff": 1, "running_ink": 1})
        blank_rows = [[0] * 128 for _ in range(64)]
        blank_rows[54][0] = 8
        self.assertEqual(section8.setup_pixels(texts, blank_rows, frame), {"visible": 2, "different": 2, "blanked_value_diff": 2, "running_ink": 0})

    def test_setup_accepts_the_calibrated_right_text_shift_only_for_the_value(self):
        texts = [{"text": "buffer length", "y": 25, "x": 1}, {"text": "120 s", "x": 118, "y": 25, "align": "right"}]
        render = [[0] * 128 for _ in range(64)]
        render[24][7] = render[24][111] = 12
        device = [row[:] for row in render]
        device[24][111], device[24][112] = 0, 12
        pixels = section8.setup_pixels(texts, device, render)
        self.assertEqual(pixels["different"], 0)
        self.assertGreater(pixels["blanked_value_diff"], 0)
        device[24][7], device[24][8] = 0, 12
        self.assertGreater(section8.setup_pixels(texts, device, render)["different"], 0)

    def test_setup_observes_all_the_copy_rings_and_requires_dated_evidence(self):
        out = self.setup_evidence()
        self.assertEqual(judge.setup_slot_length(dict(out, copies=[]))[0], judge.NOT_YET)
        self.assertEqual(judge.setup_slot_length(dict(out, run={}))[0], judge.NOT_YET)
        for changed in ({"copies": [[i, 48000, 1] for i in range(16, 30)]},
                        {"setting": 60, "start_setting": 60, "texts": [dict(t, text="60 s") if t.get("align") == "right"
                                                                      else t for t in out["texts"]]}):
            self.assertEqual(judge.setup_slot_length(dict(out, **changed))[0], judge.FAILED)

    def test_unread_slot_length_is_archived_instead_of_raising(self):
        from unittest.mock import Mock
        rig = Mock()
        rig.status.return_value = {"tier": "high", "slot_seconds": "none"}
        rig.device.ssh.return_value = "Raspberry Pi 4 Model B Rev 1.5"
        rig.this_run.return_value = self.setup_evidence()["run"]
        rig.device.sc_value.side_effect = ["high", "48000.0"]
        rig.device.sc.return_value = ""
        section8.file_start(rig)
        self.assertIsNone(rig.save_json.call_args.args[2]["lua_seconds"])
        self.assertEqual(rig.verdict.call_args.args[:2], ("8.6", judge.NOT_YET))

    def test_hidden_reduction_and_pending_glyphs_never_pass_on_matching_black_frames(self):
        for pending in (False, True):
            out = self.setup_evidence()
            expected = "(next start)" if pending else "300 s -> 120 s (memory)"
            if pending:
                out["start_setting"] = 120
            note = {"text": expected, "level": 4, "align": "left", "x": 8, "y": 32}
            texts = [dict(t, x=124 if t.get("align") == "right" else 0) for t in out["texts"]]
            texts[2] = note
            frame = [[0] * 128 for _ in range(64)]
            frame[24][113] = frame[38][7] = 15
            frame[31][126] = 4  # scroll marker, outside the note
            mask = [[0] * 128 for _ in range(64)]
            mask[31][8], mask[31][20] = 15, 15
            for visible in (2, 1, 0):
                frame[31][8] = 4 if visible >= 1 else 0
                frame[31][20] = 4 if visible == 2 else 0
                note["level"] = 4 if visible else 0
                out.update(texts=texts, pixels=section8.setup_pixels(texts, frame, frame, {expected: mask}))
                status, reason = judge.setup_slot_length(out)
                self.assertEqual(status, judge.PASSED if visible == 2 else judge.FAILED, (expected, visible, reason))
            note.update(x=80, level=4)
            frame[31][8] = frame[31][20] = 4
            out.update(pixels=section8.setup_pixels(texts, frame, frame, {expected: mask}))
            self.assertEqual(judge.setup_slot_length(out)[0], judge.FAILED)

    # pid, engine instance, received loads, slot changes, superseded loads,
    # valid frames, active checks, deferred load, live snapshots, peaks writer, take.
    empty_slot = "91,7,2,5,2,0,0,0,0,0,0"

    @unittest.skipUnless(shutil.which("sclang"), "requires local sclang")
    def test_slot_query_counts_only_the_requested_slots_live_snapshots(self):
        import subprocess
        from pathlib import Path
        from types import SimpleNamespace
        from unittest.mock import patch

        rig = SimpleNamespace(device=norns.Device("fixture"))
        # openLoadSnapshot keys end in .<zero-based slot>-<load>. A single
        # snapshot may own several files, including its interleaved stage.
        fixture = r"""
            var snapshots = Dictionary.new, zeros = 0 ! 8;
            var engine = (instanceTag: 14, bufferLoads: zeros, slotChanges: zeros,
                loadsSuperseded: { 0 }, bufferFrames: zeros, slotRecording: { false },
                takeEnding: { false }, areaState: (
                    buffers: (checks: Array.newClear(8), deferredLoads: Array.newClear(8),
                        snapshots: snapshots),
                    waveform: (pendingActions: Array.newClear(8))));
        """
        with tempfile.TemporaryDirectory() as folder:
            program = Path(folder, "slot.scd")
            def local_sc(command, wait, until):
                command = command.replace("Crone.engine", "engine")
                program.write_text("(\n" + fixture + """
                    %s.do({ |suffix|
                        var key = "/scratch.vol/strata-load-207-14." ++ suffix;
                        snapshots[key] = List[key ++ "-L.part", key ++ "-R.part", key ++ "-LR.part"];
                    });
                    try { %s; 0.exit } { |err| err.reportError; 1.exit };
                )""" % (json.dumps(suffixes), command))
                env = dict(os.environ, QT_QPA_PLATFORM="offscreen", QTWEBENGINE_DISABLE_SANDBOX="1")
                run = subprocess.run(["sclang", "-D", "-u", "0", str(program)], env=env,
                                     stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=25)
                self.assertEqual(run.returncode, 0, run.stdout)
                return run.stdout

            live = ["7-3", "7-4", "6-1"]
            with patch.object(rig.device, "sc", side_effect=local_sc):
                for suffixes, slot, expected in ((live, 8, 2), (live, 7, 1), (live, 1, 0), ([], 8, 0)):
                    with self.subTest(suffixes=suffixes, slot=slot):
                        state = {}
                        section8.read_slot(rig, slot, state)
                        self.assertEqual(state["snapshots"], expected)
                        self.assertEqual(section8.empty_engine_slot(state), expected == 0)

    def test_a_divergent_or_busy_engine_slot_is_never_used(self):
        from unittest.mock import Mock, patch
        for field in (5, 6, 7, 8, 9, 10):
            rig = Mock()
            values = self.empty_slot.split(",")
            values[field] = "1"
            rig.device.lua_value.return_value = "8"
            rig.device.sc_value.return_value = ",".join(values)
            with patch.object(section8, "capacity", return_value=self.move_evidence()), \
                    patch.object(norns, "keep_files") as backup:
                section8.file_start(rig)
            backup.assert_not_called()
            rig.device.ssh.assert_not_called()
            self.assertEqual(rig.verdict.call_args.args[1], judge.NOT_YET)

    def test_file_start_keeps_independent_readbacks_when_matron_returns_null_or_engine_fails(self):
        from unittest.mock import Mock, patch
        for bad_reply in ("rig-offset null", "null", "[]", "{", "old", "engine", "stop"):
            with self.subTest(bad_reply=bad_reply):
                rig = Mock()
                out = self.move_evidence()
                out.update(path="/fixture.wav", slot=8)
                out.pop("initial", None)
                out.pop("moved", None)
                def read_lua(command, wait, until):
                    self.assertNotIn("\n", command, "matron accepts a complete command on one line")
                    if bad_reply == "rig-offset null":
                        return "<incomplete>\nlua: attempt to yield from outside a coroutine\nrig-offset null\n"
                    if bad_reply == "old":
                        return "rig-offset-stale {}"
                    if bad_reply in ("engine", "stop"):
                        reading = dict(before=2, sent=3, start=0, seconds=150, state="loaded",
                                       elapsed=1.5, wakes=11, matron_gap_s=0.02)
                        return until + json.dumps(reading)
                    return until + bad_reply
                rig.device.lua.side_effect = read_lua
                def read_sc(command, wait, until):
                    if until.startswith("rig-pcm-"):
                        if bad_reply == "stop":
                            raise KeyboardInterrupt()
                        return until + ",".join(str(n) for n in out["source"]["pcm"]["0"])
                    if until == "rig-decodes ":
                        return "rig-decodes 0.04,0.04,0.04"
                    return until.strip()
                rig.device.sc.side_effect = read_sc
                if bad_reply == "engine":
                    rig.device.sc_value.side_effect = [self.empty_slot, norns.RigError("engine metadata lost")]
                else:
                    rig.device.sc_value.side_effect = [self.empty_slot, "3,14400000,96000"]
                with patch.object(section8.time, "sleep"), patch.object(section1388, "tick_read", return_value=0.01):
                    if bad_reply == "stop":
                        with self.assertRaises(KeyboardInterrupt):
                            section8.measure_offsets(rig, out)
                    else:
                        section8.measure_offsets(rig, out)
                self.assertEqual(rig.device.lua.call_count, 1)
                self.assertNotIn("moved", out)
                trial = out["initial"]
                self.assertEqual(trial["engine_gap_s"], 0.01)
                if bad_reply != "stop":
                    self.assertEqual(trial["pcm"], out["source"]["pcm"]["0"])
                    self.assertTrue(trial["errors"])
                if bad_reply != "engine":
                    self.assertEqual(trial["received"], 3)
                self.assertIn("matron", trial["raw"])
                if bad_reply == "rig-offset null":
                    self.assertIn("yield from outside", trial["raw"]["matron"])
                self.assertEqual(judge.file_start(out)[0], judge.NOT_YET)

    def test_file_start_moves_only_after_the_initial_load_is_matched_to_engine_and_audio(self):
        from unittest.mock import Mock, patch
        for metadata, seconds, valid in (("3,14400000,96000", 150, True), ("2,14400000,96000", 150, False),
                                         ("3,0,48000", 150, False), ("3,14400000,96000", 1, False)):
            with self.subTest(metadata=metadata, seconds=seconds):
                rig = Mock()
                out = self.move_evidence()
                out.update(path="/fixture.wav", slot=8)
                out.pop("initial")
                out.pop("moved")
                markers = []
                def read_lua(command, wait, until):
                    self.assertNotIn("\n", command)
                    start, expected = (0, 2) if not markers else (75, 3)
                    self.assertIn(', %d, %d, "' % (start, expected), command)
                    markers.append(until)
                    return until + json.dumps(dict(before=2 + (start > 0), sent=3 + (start > 0), start=start,
                                                   seconds=seconds, state="loaded", elapsed=1.5, wakes=11, matron_gap_s=0.02))
                def read_sc(command, wait, until):
                    if until.startswith("rig-pcm-"):
                        self.assertIn(until, command)
                        values = out["source"]["pcm"]["0" if len(markers) == 1 else "75"]
                        return until + ",".join(map(str, values))
                    if until == "rig-decodes ":
                        return "rig-decodes 0.04,0.04,0.04"
                    return until.strip()
                rig.device.lua.side_effect = read_lua
                rig.device.sc.side_effect = read_sc
                rig.device.sc_value.side_effect = [self.empty_slot, metadata, "4,14400000,96000"]
                with patch.object(section8.time, "sleep"), patch.object(section1388, "tick_read", return_value=0.01):
                    section8.measure_offsets(rig, out)
                self.assertEqual(len(set(markers)), 2 if valid else 1)
                self.assertEqual("moved" in out, valid)
                if valid:
                    self.assertEqual(out["moved"]["pcm"], out["source"]["pcm"]["75"])
                    self.assertFalse(out["moved"]["errors"])

    def test_file_start_retains_originals_until_lua_and_engine_confirm_the_slot_is_empty(self):
        from unittest.mock import Mock, patch
        for matron, final, retain in (
                (True, "91,7,3,7,3,0,0,0,0,0,0", False),
                (True, "91,7,3,6,3,0,0,0,0,0,0", True),  # load itself changed the slot; clear was lost
                (True, "91,7,3,7,3,0,1,0,0,0,0", True),  # a pending decoder still has zero frames
                (True, "91,7,3,7,3,0,0,0,1,0,0", True),  # a server read still owns its snapshot
                (True, "91,7,2,6,2,0,0,0,0,0,0", True),  # issued load never received
                (True, "91,8,3,7,3,0,0,0,0,0,0", True),  # a replacement engine
                (True, "91,7,3,7,3,14400000,0,0,0,0,0", True),
                (False, "91,7,3,7,3,0,0,0,0,0,0", True), (True, None, True)):
            with self.subTest(matron=matron, final=final):
                rig = Mock()
                rig.device.sc.return_value = "rig-tick off"
                if matron:
                    rig.report.return_value = {"slot": "empty", "samples": "true", "cleared": "true", "loads": "3"}
                else:
                    rig.report.side_effect = norns.RigError("matron unreachable")
                rig.device.sc_value.return_value = final
                out = {"slot": 8, "path": "/fixture.wav", "initial": {"token": "trial"},
                       "slot_baseline": {"pid": 91, "instance": 7, "loads": 2, "changes": 5, "superseded": 2}}
                kept = norns.KeptFiles({"files": [["data", "samples.data", True]]})
                with patch.object(section8, "SLOT_SETTLE_S", 0), patch.object(norns, "put_back_files") as restore:
                    section8.file_start_cleanup(rig, out, kept)
                self.assertEqual(restore.call_args.kwargs["retain_original"], retain)
                self.assertEqual(out["recovery_readbacks"]["engine"]["raw"], final)
                self.assertTrue(rig.save_json.called)

    def test_file_start_saves_final_evidence_when_initial_matron_status_fails(self):
        from unittest.mock import Mock, patch
        rig = Mock()
        rig.this_run.return_value = {"date": "before", "commit": "tree"}
        with patch.object(section8, "capacity", side_effect=norns.RigError("matron unreachable")):
            self.assertEqual(section8.file_start(rig), 1)
        self.assertIn("matron unreachable", rig.save_json.call_args.args[2]["measurement_error"])
        self.assertEqual(rig.save_json.call_args.args[2]["run"], rig.this_run.return_value)
        self.assertEqual(rig.verdict.call_args.args[1], judge.NOT_YET)

    def test_missing_cleanup_status_still_restores_each_file_and_saves_evidence(self):
        from unittest.mock import Mock, patch
        rig = Mock()
        rig.device.lua_value.return_value = "8"
        rig.device.sc_value.return_value = self.empty_slot
        rig.device.ssh.return_value = json.dumps(self.move_evidence()["source"])
        rig.report.side_effect = norns.RigError("status timeout")
        kept = norns.KeptFiles({"files": [["folder", "buf8.peaks", True], ["folder", "buffers.data", False]]})
        with patch.object(section8, "capacity", return_value=self.move_evidence()), \
                patch.object(section8, "measure_offsets"), patch.object(norns, "keep_files", return_value=kept), \
                patch.object(norns, "put_back_files") as restore:
            try:
                result = section8.file_start(rig)
            except norns.RigError:
                result = 1
        self.assertEqual([call.kwargs["entries"] for call in restore.call_args_list], [[key] for key in kept])
        self.assertEqual([call.kwargs["retain_original"] for call in restore.call_args_list], [True, True])
        self.assertNotEqual(result, 0)
        out = rig.save_json.call_args.args[2]
        self.assertIn("status timeout", out["cleanup"]["slot"])
        self.assertEqual(out["cleanup"]["buf8.peaks"], "restored")
        self.assertEqual(out["cleanup"]["buffers.data"], "restored")
        self.assertEqual(out["retained_originals"], [kept.original(entry) for entry in kept])
        self.assertEqual(rig.verdict.call_args.args[1], judge.NOT_YET)
        self.assertIn("cleanup", rig.verdict.call_args.args[2])

    def test_interrupt_during_cleanup_restores_every_original_before_reraising(self):
        from unittest.mock import Mock, patch
        rig = Mock()
        rig.device.lua_value.return_value = "8"
        rig.device.sc_value.return_value = self.empty_slot
        rig.device.ssh.return_value = json.dumps(self.move_evidence()["source"])
        rig.device.sc.return_value = "rig-tick off"
        rig.report.side_effect = KeyboardInterrupt()
        snapshots = []
        rig.save_json.side_effect = lambda section, name, out: snapshots.append((name, dict(out.get("cleanup") or {})))
        kept = {}
        def prepare(rig, entries):
            kept.update(dict.fromkeys(entries, False))
            return norns.KeptFiles({"files": [[*entry, present] for entry, present in kept.items()]})
        with patch.object(section8, "capacity", return_value=self.move_evidence()), \
                patch.object(section8, "measure_offsets"), patch.object(norns, "keep_files", side_effect=prepare), \
                patch.object(norns, "put_back_files") as restore, self.assertRaises(KeyboardInterrupt):
            section8.file_start(rig)
        self.assertCountEqual([entry[1] for entry in kept], ["buf8.peaks", "buffers.data", "samples.data"])
        self.assertEqual([call.kwargs["entries"] for call in restore.call_args_list], [[key] for key in kept])
        self.assertTrue(any(name == "file-start-recovery" for name, _ in snapshots))
        self.assertIn("KeyboardInterrupt", snapshots[-1][1]["slot"])
        self.assertTrue(all(snapshots[-1][1][name] == "restored" for _, name in kept))

    def test_independent_cleanup_and_measurement_errors_keep_a_proved_wrong_offset_failed(self):
        out = self.move_evidence()
        out["moved"]["pcm"] = out["initial"]["pcm"]
        for error in ({"cleanup": {"ticker": "lost receipt"}}, {"measurement_error": "lost final report"},
                      {"decodes": [], "cleanup": {"ticker": "lost receipt"}}):
            status, what = judge.file_start(dict(out, **error))
            self.assertEqual(status, judge.FAILED, what)
            self.assertIn("stereo samples", what)
            self.assertIn("lost", what)

    def setup_evidence(self):
        return {"model": "Raspberry Pi 4 Model B Rev 1.5", "run": {"commit": "a" * 40, "date": "2026-12-03"},
                "lua_tier": "high", "engine_tier": "high", "lua_seconds": 120, "server_rate": 48000,
                "slots": [[i, 5760000, 1] for i in range(16)], "copies": [[i, 192000, 1] for i in range(16, 30)],
                "setting": 300, "start_setting": 300,
                "texts": [{"text": "buffer length", "y": 25, "align": "left"},
                          {"text": "300 s", "y": 25, "align": "right"},
                          {"text": "300 s -> 120 s (memory)", "x": 8, "y": 32, "align": "left", "level": 4},
                          {"text": "running: high, 120 s", "y": 39}],
                "pixels": {"visible": 120, "different": 0, "blanked_value_diff": 12, "running_ink": 55,
                           "notes": {"300 s -> 120 s (memory)": {"glyph_pixels": 148, "missing": 0}}},
                "page": "SETUP", "position_restored": True}

    def test_setup_compares_the_rendered_row_with_the_server_allocation(self):
        out = self.setup_evidence()
        self.assertEqual(judge.setup_slot_length(out)[0], judge.PASSED)
        for changed in ({"slots": []}, {"slots": [out["slots"][0]] * 16}, {"model": "Compute Module 3"},
                        {"texts": []}, {"pixels": {}}, {"pixels": {"visible": 0, "different": 0}},
                        {"page": "BUFFER"}):
            self.assertEqual(judge.setup_slot_length(dict(out, **changed))[0], judge.NOT_YET, changed)
        for changed in ({"lua_seconds": 60}, {"slots": [[i, 2880000, 1] for i in range(16)]},
                        {"texts": out["texts"][:-1] + [{"text": "running: high, 60 s", "y": 39}]},
                        {"texts": out["texts"][:2] + out["texts"][3:]},
                        {"pixels": {"visible": 120, "different": 4, "blanked_value_diff": 12}}):
            self.assertEqual(judge.setup_slot_length(dict(out, **changed))[0], judge.FAILED, changed)
        wrong_row = out["texts"][:1] + [dict(out["texts"][1], y=18)] + out["texts"][2:]
        self.assertNotEqual(judge.setup_slot_length(dict(out, texts=wrong_row))[0], judge.PASSED)

    def test_an_unlit_running_row_cannot_pass_with_a_lit_value(self):
        out = self.setup_evidence()
        self.assertEqual(judge.setup_slot_length(dict(out, pixels=dict(out["pixels"], running_ink=0)))[0], judge.NOT_YET)

    def test_setup_requires_the_image_comparison_to_detect_a_blanked_length_value(self):
        out = self.setup_evidence()
        self.assertEqual(judge.setup_slot_length(dict(out, pixels=dict(out["pixels"], blanked_value_diff=0)))[0],
                         judge.NOT_YET)

    def move_evidence(self):
        out = self.setup_evidence()
        out.update(lua_seconds=300, slots=[[i, 14400000, 1] for i in range(16)], slot=8,
                   source={"rate": 96000, "frames": 28800000, "channels": 2, "width": 2, "sha256": "c" * 64,
                           "indexes": [0, 7200000, 14399999], "pcm": {"0": [1, -2, 3, -4, 5, -6],
                                                                     "75": [7, -8, 9, -10, 11, -12]}},
                   stall_s=0.5, proof_gap_s=0.495, decodes=[0.04, 0.045, 0.04], quiet_gap_s=0.005)
        for number, (key, offset) in enumerate((("initial", 0), ("moved", 75)), 8):
            out[key] = {"before": number - 1, "sent": number, "received": number, "start": offset, "state": "loaded",
                        "frames": 14400000, "rate": 96000, "seconds": 150, "elapsed": 4.3,
                        "matron_gap_s": .023, "wakes": 400, "engine_gap_s": .011,
                        "pcm": list(out["source"]["pcm"][str(offset)])}
        return out

    def test_file_start_matches_the_reloaded_audio_and_measures_responsiveness(self):
        out = self.move_evidence()
        status, what = judge.file_start(out)
        self.assertEqual(status, judge.NOT_YET, what)
        self.assertIn("acceptable", what)
        self.assertIn("4.30 s", what)
        for changed in ({"pcm": out["initial"]["pcm"]}, {"engine_gap_s": .5}, {"frames": 14399999}):
            status, what = judge.file_start(dict(out, moved=dict(out["moved"], **changed)))
            self.assertEqual(status, judge.FAILED, (changed, what))
        for change in ({"source": dict(out["source"], pcm={"0": [1] * 6, "75": [1] * 6})},
                       {"moved": dict(out["moved"], received=8)}, {"moved": dict(out["moved"], wakes=0)},
                       {"moved": dict(out["moved"], pcm=None)}, {"proof_gap_s": 0.01}, {"decodes": []}):
            status, what = judge.file_start(dict(out, **change))
            self.assertEqual(status, judge.NOT_YET, (change, what))
            self.assertNotIn("acceptable", what, change)


class Section4(unittest.TestCase):
    """Section 4's verdicts (section4.py), from measures a run saves."""

    def setUp(self):
        inside_window(self)  # these steps' stand-ins run inside the set-aside window (#1792)

    def freeze(self, **change):
        out = {"console_coverage": observed_consoles(), "f1": 220.0, "f2": 330.0,
               "synth": {"frozen": {"f1_db": -30.0, "f2_db": -70.0}, "control": {"f1_db": -72.0, "f2_db": -31.0},
                         "clicks": 0},
               "buffer": {"frozen_ratio": 1.01, "control_ratio": 1.9, "clicks": 0,
                          "frozen_fft_db": [-32] * 4, "control_fft_db": [-32] * 4},
               "spectral": {"level_change_db": -0.8, "control_change_db": -15.2, "max_band_db": 0.2, "buzz": [-30.0, 20.0], "clicks": 0},
               "faults": []}
        for key, value in change.items():
            out[key] = dict(out[key], **value) if isinstance(value, dict) else value
        return out

    def test_freeze_measurement_keeps_the_drained_peers_fault_through_live_and_replay(self):
        from contextlib import ExitStack
        from unittest.mock import Mock, patch
        import rejudge
        import rig
        import socket
        import threading

        workspace = tempfile.TemporaryDirectory()
        self.addCleanup(workspace.cleanup)
        run = rig.Rig("loopback", workspace.name, results_path=os.path.join(workspace.name, "RESULTS.md"))
        prior = self.freeze(tier="standard", spectral=None)
        run.save_json("4", "freeze-hold", prior)
        run.verdict("4.1", *judge.freeze_hold(prior), evidence="4/freeze-hold.json")
        for fault_name, interrupted in (("matron", True), ("sclang", True), (None, True),
                                        ("matron", False), (None, False)):
            with self.subTest(fault=fault_name, interrupt=interrupted), ExitStack() as stack:
                evidence = self.freeze(tier="standard", spectral=None)
                del evidence["console_coverage"], evidence["faults"]
                clients, threads, ports = {}, [], {"matron": norns.LUA_PORT, "sclang": norns.SC_PORT}

                def peer(sock, name):
                    _, opcode, token = consoles.repl.read_frame(sock)
                    if opcode == consoles.repl.OPCODE_PING:
                        if fault_name == name:
                            consoles.repl.send_frame(sock, consoles.repl.OPCODE_TEXT, b"Segmentation fault during freeze\n")
                        consoles.repl.send_frame(sock, consoles.repl.OPCODE_PONG, token)

                for name, port in ports.items():
                    client, server = socket.socketpair()
                    clients[port] = stack.enter_context(client)
                    stack.enter_context(server)
                    server.settimeout(5)
                    thread = threading.Thread(target=peer, args=(server, name), daemon=True)
                    thread.start()
                    threads.append(thread)
                stack.enter_context(patch.object(consoles.socket, "create_connection", side_effect=lambda addr, **kw: clients[addr[1]]))
                stack.enter_context(patch.object(consoles.repl, "handshake", return_value=b""))
                stack.enter_context(patch.multiple(section4, begin=Mock(return_value={}), end=Mock()))
                run.listen("4")
                interrupt = KeyboardInterrupt("stop interrupted")
                if interrupted:
                    stopped = run.listeners[0 if fault_name == "sclang" else 1]
                    stop = stopped.stop
                    def stop_on_retry():
                        stopped.stop = stop
                        raise interrupt
                    stopped.stop = stop_on_retry
                    with self.assertRaises(KeyboardInterrupt) as caught:
                        with section4.measurement(run, evidence, "4.1", "freeze-hold", judge.freeze_hold):
                            pass
                    self.assertIs(caught.exception, interrupt)
                else:
                    with section4.measurement(run, evidence, "4.1", "freeze-hold", judge.freeze_hold):
                        pass
                for thread in threads:
                    thread.join(4)
                    self.assertFalse(thread.is_alive())
                result = run.read_json("4/freeze-hold.json", {})
                self.assertEqual(run.listeners, [])
                window, = result["console_coverage"]
                self.assertEqual((window["matron"], window["sclang"]), ("observed", "observed"))
                expected = judge.FAILED if fault_name else judge.NOT_YET if interrupted else judge.PASSED
                if fault_name:
                    path = window["logs"][fault_name]
                    self.assertEqual(result["faults"], [[os.path.basename(path), "crash", "Segmentation fault during freeze"]])
                else:
                    self.assertEqual(result["faults"], [])
                self.assertEqual(run.read_json("verdicts.json", {})["4.1"]["verdict"], expected)
                rejudge.rejudge(run, ["4.1"])
                self.assertEqual(run.read_json("verdicts.json", {})["4.1"]["verdict"], expected)

    def test_section4_peer_read_error_cannot_mask_a_stop_interrupt_or_hide_a_later_fault(self):
        from unittest.mock import Mock, patch
        import rig
        with tempfile.TemporaryDirectory() as folder:
            run = rig.Rig("loopback", folder, results_path=os.path.join(folder, "RESULTS.md"))
            run.console_start = 2
            interrupted = KeyboardInterrupt("matron stop")
            matron = Mock(port=norns.LUA_PORT, path=os.path.join(folder, "4/matron.txt"))
            matron.stop.side_effect = [interrupted, None]
            sclang = Mock(port=norns.SC_PORT, path=os.path.join(folder, "4/sclang.txt"))
            run.listeners = [matron, sclang]
            out = {}
            lines = ["1.0 rig-console: listening to loopback:%d" % norns.SC_PORT, "3.0 Segmentation fault"]
            faults = [("sclang.txt", "crash", "Segmentation fault")]
            with patch.object(run, "read_console_log", side_effect=[ValueError("matron read failed"), (lines, faults)]), \
                 patch("time.time", return_value=4), self.assertRaises(KeyboardInterrupt) as caught:
                run.quiet(out, preserve_faults=True)
            self.assertIs(caught.exception, interrupted)
            self.assertEqual(out["faults"], faults)
            self.assertIn("matron read failed", out["console_read_errors"][0])
            self.assertNotEqual(out["console_coverage"][0]["sclang"], "observed")

    def test_section4_retains_listener_ownership_and_counts_each_recurrence_once(self):
        from unittest.mock import Mock, patch
        import rig
        with tempfile.TemporaryDirectory() as folder:
            run = rig.Rig("loopback", folder, results_path=os.path.join(folder, "RESULTS.md"))
            run.console_start = 2
            path = run.evidence_path("4", "sclang-current.txt")
            current = Mock(port=norns.SC_PORT, path=path)
            absent = Mock(port=norns.LUA_PORT, path=os.path.join(folder, "4/missing.txt"))
            original = KeyboardInterrupt("matron close")
            absent.stop.side_effect = [original, TimeoutError("matron still owned")]
            current.stop.side_effect = [TimeoutError("sclang close"), TimeoutError("sclang still owned")]
            run.listeners = [absent, current]
            recurrence = "3.5 ERROR: not loaded: the scenes in no PSET could not be kept\n"
            with open(path, "w") as handle:
                handle.write("1.0 rig-console: listening to loopback:%d\n" % norns.SC_PORT + recurrence * 2)
            out = {}
            with patch("time.time", return_value=4), self.assertRaises(KeyboardInterrupt) as caught:
                run.quiet(out, preserve_faults=True)
            self.assertIs(caught.exception, original)
            self.assertIn("sclang close", str(original.__cause__))
            self.assertEqual(run.listeners, [absent, current])
            window, = out["console_coverage"]
            self.assertIn("unreadable", window["matron"])
            self.assertNotEqual(window["sclang"], "observed")
            self.assertEqual(len(out["faults"]), 2)
            self.assertEqual(judge.unfiled(out["faults"]), [])
            self.assertEqual(len(run.read_json("recurrences.json", {})["#1385"]), 2)
            with open(path, "a") as handle:
                handle.write(recurrence + "5.0 rig-console: drained\n5.1 rig-console: stopped\n")
            for listener in run.listeners:
                listener.stop.side_effect = None
            with patch("time.time", return_value=4):
                run.quiet()
            self.assertEqual(len(run.read_json("recurrences.json", {})["#1385"]), 3)
            self.assertEqual(run.listeners, [])

    def test_4_1_freeze_holds_on_a_synth_and_a_buffer_voice_and_spectral_holds_smoothly(self):
        # the spectral half as phase 2 measured it (no mode read back, no test only spectral passes): NOT YET,
        # the synth and buffer halves judged in the text (review finding 2)
        verdict, what = judge.freeze_hold(self.freeze())
        self.assertEqual(verdict, "NOT YET", what)
        self.assertIn("judged: synth voice frozen at 220 Hz then retuned to 330 Hz: 220 Hz's own partials 40.0 dB "
                      "over 330 Hz's (unfrozen: -41.0 dB)", what)
        self.assertIn("not yet: the spectral half", what)
        self.assertIn("cannot tell spectral from hold", what)
        self.assertEqual(judge.freeze_hold(self.freeze(synth={"frozen": {"f1_db": -60.0, "f2_db": -30.0}}))[0],
                         "FAILED")
        # an unfrozen control still on 220 Hz: blind
        self.assertIn("blind", judge.freeze_hold(self.freeze(synth={"control": {"f1_db": -30.0, "f2_db": -60.0}}))[1])
        self.assertEqual(judge.freeze_hold(self.freeze(buffer={"frozen_ratio": 1.5}))[0], "FAILED")
        verdict, what = judge.freeze_hold(self.freeze(buffer={"control_ratio": 1.01}))
        self.assertEqual(verdict, "FAILED")
        self.assertIn("blind", what)
        self.assertEqual(judge.freeze_hold(self.freeze(synth={"clicks": 2}))[0], "FAILED")
        # standard tier: no spectral freeze to judge, the item's two holds decide it
        verdict, what = judge.freeze_hold(self.freeze(spectral=None, tier="standard"))
        self.assertEqual(verdict, "PASSED")
        self.assertIn("no spectral freeze on standard", what)
        self.assertEqual(judge.freeze_hold(self.freeze(spectral=None, tier="high"))[0], "NOT YET")
        # the spectral half judged only with its mode read back and a test only spectral passes
        spectral = {"mode": "spectral", "only_spectral": {"spectral_ratio": 1.01, "hold_ratio": 1.6},
                    "trials": [{"fft_window_db": [-32] * 4} for _ in range(3)],
                    "unscanned": {"fft_window_db": [-32] * 4}, "hold_fft_db": [-33] * 4,
                    "buzz": [-20.7, 15.5], "line": [7.0, 22.0], "line_proof": [25.0, 40.0]}
        verdict, what = judge.freeze_hold(self.freeze(spectral=spectral))
        self.assertEqual(verdict, "PASSED", what)
        self.assertIn("an injected 10 % buzz at 40 Hz stands 25.0 dB", what)
        # the buzz line must be shown failing on an injected buzz, and the hold must not buzz; am_line's band
        # maximum is told, not judged (a wandering level puts it at the band's edge)
        unproven = {k: v for k, v in spectral.items() if k != "line_proof"}
        verdict, what = judge.freeze_hold(self.freeze(spectral=unproven))
        self.assertEqual(verdict, "NOT YET", what)
        self.assertIn("buzz", what)
        self.assertEqual(judge.freeze_hold(self.freeze(spectral=dict(spectral, line=[18.0, 30.0])))[0], "FAILED")
        self.assertIn("blind", judge.freeze_hold(self.freeze(spectral=dict(spectral, line_proof=[9.0, 40.0])))[1])
        self.assertEqual(judge.freeze_hold(self.freeze(spectral=dict(spectral, buzz=[-15.0, 16.0])))[0], "PASSED")
        # the clicks judged are the unscanned hold's; the scanned holds' are told
        verdict, what = judge.freeze_hold(self.freeze(spectral=dict(spectral, clicks=0, scan_clicks=3)))
        self.assertEqual(verdict, "PASSED", what)
        self.assertIn("3 clicks in the scanned holds (told", what)
        self.assertEqual(judge.freeze_hold(self.freeze(spectral=dict(spectral, clicks=1, scan_clicks=0)))[0], "FAILED")
        self.assertEqual(judge.freeze_hold(self.freeze(spectral=dict(spectral, mode="hold")))[0], "FAILED")
        failed = dict(spectral, only_spectral={"spectral_ratio": 1.5, "hold_ratio": 1.6})
        self.assertEqual(judge.freeze_hold(self.freeze(spectral=failed))[0], "FAILED")
        blind = dict(spectral, only_spectral={"spectral_ratio": 1.01, "hold_ratio": 1.01})
        self.assertIn("blind", judge.freeze_hold(self.freeze(spectral=blind))[1])

        whole_second = dict(spectral, trials=[{"window_db": [-30] * 4}] * 3)
        self.assertEqual(judge.freeze_hold(self.freeze(spectral=whole_second))[0], "NOT YET")
        for key, value in (("trials", [{"fft_window_db": [-32] * 4}] * 2),
                           ("trials", [{"fft_window_db": [-32, -150, -32, -32]}] * 3),
                           ("hold_fft_db", [-32, -32, -32]), ("unscanned", {"fft_window_db": [-150] * 4})):
            with self.subTest(key=key, value=value):
                self.assertEqual(judge.freeze_hold(self.freeze(spectral=dict(spectral, **{key: value})))[0], "NOT YET")

        self.assertEqual(judge.freeze_hold(self.freeze(spectral=dict(spectral, line_proof=[25, 73])))[0], "FAILED")
        self.assertEqual(judge.freeze_hold(self.freeze(spectral=dict(spectral, line_proof=[25, 40.25])))[0], "PASSED")
        self.assertEqual(judge.freeze_hold(self.freeze(spectral=dict(spectral, line_proof=[25, 40.5])))[0], "FAILED")
        self.assertEqual(judge.freeze_hold(self.freeze(spectral=dict(spectral, line_proof=[25])))[0], "NOT YET")

    def test_4_1_pitch_windows_preserve_silence_and_truncation(self):
        rate = 8000
        tone = [0.2 * math.sin(2 * math.pi * 440 * n / rate) for n in range(rate)]
        pitches, levels = section4.window_dominants(tone + [0.] * rate + tone[:500], rate, skip=0)
        self.assertAlmostEqual(pitches[0], 440, delta=2)
        self.assertIsNone(pitches[1])
        self.assertEqual(len(levels), 2)
        self.assertLess(levels[1], judge.LATE_SILENT_DB)
        self.assertEqual(section4.window_dominants([], rate), ([], []))
        self.assertEqual(section4.window_dominants([0.05] * rate, rate, skip=0)[0], [None])

    def test_4_1_only_audio_in_the_pitch_fft_can_supply_a_pitch(self):
        # Both FFTs read silence. A tone between them makes the full second loud.
        rate = RATE
        samples = [0.] * rate
        start = rate // 3
        for j in range(rate // 5):
            samples[start + j] = .2 * math.sin(2 * math.pi * 410 * j / rate)
        pitches, levels = section4.window_dominants(samples, rate, skip=0)
        self.assertEqual(pitches, [None])
        self.assertLess(levels[0], judge.LATE_SILENT_DB)

    def test_4_2_grains_start_in_the_loop_region_forward_and_reversed(self):
        inside = {"onsets": 60, "inside": 0.98, "tones": {"600": 59, "1200": 1}}
        out = {"forward": inside, "reverse": inside, "proof": {"onsets": 60, "inside": 0.8},
               "spill": {"forward": {"600": 43.2, "1200": 32.7}, "reverse": {"600": 41.4, "300": 33.7}}}
        # uncalibrated (no short region, no few-percent escape proof: review finding 4): NOT YET with its figures
        verdict, what = judge.loop_region(out)
        self.assertEqual(verdict, "NOT YET", what)
        self.assertIn("not calibrated", what)
        self.assertIn("reverse: 98 % of 60 grains began on the region's tone", what)
        one_way = {"onsets": 55, "outside": 0}
        short = {"onsets": 110, "outside": 0, "forward": one_way, "reverse": one_way}
        out = dict(out, short=short, escape={"onsets": 60, "outside": 4})
        for way in ("forward", "reverse"):
            for count in (0, 49):
                with self.subTest(way=way, count=count):
                    incomplete = dict(short, **{way: {"onsets": count, "outside": 0}})
                    self.assertEqual(judge.loop_region(dict(out, short=incomplete))[0], "NOT YET")
            escaped = dict(short, **{way: {"onsets": 55, "outside": 2}})
            self.assertEqual(judge.loop_region(dict(out, short=escaped))[0], "FAILED")
        self.assertEqual(judge.loop_region(dict(out, proof={"onsets": 0, "inside": 0}))[0], "NOT YET")
        self.assertEqual(judge.loop_region(out)[0], "PASSED")
        self.assertEqual(judge.loop_region(dict(out, short={"onsets": 60, "outside": 2}))[0], "FAILED")
        # under 50 grains of the short region: a check not made, NOT YET (two outside still fail)
        self.assertEqual(judge.loop_region(dict(out, short={"onsets": 30, "outside": 0}))[0], "NOT YET")
        self.assertEqual(judge.loop_region(dict(out, short={"onsets": 30, "outside": 2}))[0], "FAILED")
        self.assertEqual(judge.loop_region(dict(out, escape={"onsets": 30, "outside": 4}))[0], "NOT YET")
        self.assertIn("blind", judge.loop_region(dict(out, escape={"onsets": 60, "outside": 0}))[1])
        self.assertIn("as designed", what)
        self.assertEqual(judge.loop_region(dict(out, reverse={"onsets": 60, "inside": 0.7}))[0], "FAILED")
        self.assertEqual(judge.loop_region(dict(out, forward={"onsets": 5, "inside": 1.0}))[0], "NOT YET")
        self.assertIn("blind", judge.loop_region(dict(out, proof={"onsets": 60, "inside": 0.99}))[1])

    def test_4_3_reverse_and_jitter_are_audible_and_quantize_keeps_the_key(self):
        out = {"rising": {"0": 0.95, "100": 0.04}, "spread": {"0": 0.1, "12": 3.5},
               "in_scale": {"off": 0.45, "on": 0.97}}
        # the lines were moved onto a failing run's figures (review finding 3): NOT YET until calibrated on
        # known signals, its figures kept; a contrast that fails still fails
        verdict, what = judge.variation(out)
        self.assertEqual(verdict, "NOT YET", what)
        self.assertIn("not calibrated", what)
        self.assertEqual(judge.variation(dict(out, rising={"0": 0.55, "100": 0.45}))[0], "FAILED")
        for broken in ({"rising": {"0": 0.95, "100": 0.9}}, {"spread": {"0": 0.1, "12": 0.2}},
                       {"in_scale": {"off": 0.45, "on": 0.6}}):
            self.assertEqual(judge.variation(dict(out, **broken))[0], "FAILED", broken)
        # quantize off already in key: the measure cannot tell
        self.assertIn("blind", judge.variation(dict(out, in_scale={"off": 0.95, "on": 0.97}))[1])
        # calibrated: sox's straight and reversed chirps read on their sides of the lines (the files themselves,
        # and the reversed file through Strata at reverse 0), and quantize judged per grain over three takes
        calibrated = dict(out, references={"straight_file": 0.9, "reversed_file": 0.1, "reversed_through": 0.3},
                          quantize={"on": {"in_key": 58, "grains": 60, "takes": 3},
                                    "off": {"in_key": 25, "grains": 60, "takes": 3}})
        on, off = calibrated["quantize"]["on"], calibrated["quantize"]["off"]
        self.assertEqual(judge.variation(calibrated)[0], "NOT YET")
        on["by_take"] = [{"in_key": n, "grains": 20} for n in (20, 19, 19)]
        off["by_take"] = [{"in_key": n, "grains": 20} for n in (8, 8, 9)]
        for name, in_key in (("on", 58), ("off", 25)):
            pooled = dict(calibrated["quantize"][name], by_take=[{"grains": 60, "in_key": in_key},
                                                                {"grains": 0, "in_key": 0}, {"grains": 0, "in_key": 0}])
            settings = dict(calibrated["quantize"], **{name: pooled})
            self.assertEqual(judge.variation(dict(calibrated, quantize=settings))[0], "NOT YET", name)
        verdict, what = judge.variation(calibrated)
        self.assertEqual(verdict, "PASSED", what)
        self.assertIn("grains in C major with quantize on: 58 of 60 (3 takes), off: 25 of 60", what)
        self.assertIn("the reversed file through Strata at reverse 0: 0.30", what)
        for broken in ({"reversed_through": 0.5}, {"straight_file": 0.5}, {"reversed_file": 0.5}):
            refs = dict(calibrated["references"], **broken)
            self.assertIn("blind", judge.variation(dict(calibrated, references=refs))[1], broken)
        out_of_key = dict(calibrated, quantize=dict(calibrated["quantize"], on={"in_key": 50, "grains": 60, "takes": 3}))
        self.assertEqual(judge.variation(out_of_key)[0], "FAILED")
        in_key_off = dict(calibrated, quantize=dict(calibrated["quantize"], off={"in_key": 55, "grains": 60, "takes": 3}))
        self.assertIn("blind", judge.variation(in_key_off)[1])
        # too few grains or takes: not yet, never a pass
        for short in ({"in_key": 20, "grains": 20, "takes": 3}, {"in_key": 60, "grains": 60, "takes": 1}):
            verdict, what = judge.variation(dict(calibrated, quantize=dict(calibrated["quantize"], on=short)))
            self.assertEqual(verdict, "NOT YET", (short, what))
        self.assertEqual(judge.variation({k: v for k, v in calibrated.items() if k != "quantize"})[0], "NOT YET")

    def test_4_3_collector_keeps_the_grains_each_take_supplies(self):
        from contextlib import nullcontext
        from unittest.mock import Mock, patch
        with patch.object(section4, "measured_take", side_effect=lambda *args: nullcontext((8000, [[]], {}))), patch.object(
                section4, "grain_pitches", side_effect=[[261.63, 277.18], [], [261.63]]):
            out = {"quantize": {}, "grain_hz": {}}
            section4.quantize_takes(Mock(), "on", out)
            by_take, pitches = out["quantize"]["on"]["by_take"], out["grain_hz"]["on"]
        self.assertEqual(by_take, [{"grains": 2, "in_key": 1}, {"grains": 0, "in_key": 0}, {"grains": 1, "in_key": 1}])
        self.assertEqual(pitches, [261.6, 277.2, 261.6])

    @unittest.skipUnless(shutil.which("lua"), "the native norns parameter fixture needs Lua")
    def test_setup_ack_rollback_preserves_the_working_player_and_slot(self):
        from pathlib import Path
        import subprocess
        from unittest.mock import Mock, patch
        import rig as rig_module

        for stage in ("before", "partial", "lost_ack", "file_backup", "release", "success"):
            with self.subTest(stage=stage), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                r = rig_module.Rig("offline.invalid", str(root / "ledger"))
                shell = DeviceFiles().shell_device(folder)
                (root / norns.RIG_AUDIO).mkdir(parents=True)
                slot = root / "slot.wav"
                slot.write_bytes(b"player sample")
                inode = slot.stat().st_ino
                program = ["""
arg[0]="test/run.lua"; package.path="test/?.lua;"..package.path
local h=require("helpers"); local c=h.load_strata(); h.finish_startup(c)
rig=dofile("test/device/driver.lua"); local S=rig.state()
if not S.voices[2].active then toggle_voice(2) end; params:set("reverb_mix",0.47); params:set("filter_mix",0.25)
S.fx_last_mix.filter=0.88; S.buffers[8].seconds=4
local original_undo={values={v2_mute=0, reverb_mix=0.47}}; S.undo=original_undo
local silence_events=0; S.register_silence_change(function() silence_events=silence_events+1 end)
rig.status=function() end
local mapping={value=19,echo=true}; norns.pmap={data={reverb_mix=mapping}}
local set=params.set
params.set=function(p,id,...)
  if id=="reverb_mix" and norns.pmap.data[id] then mapping.value=99 end
  return set(p,id,...)
end
"""]

                def lua(code, wait, until):
                    if stage == "before":
                        raise norns.RigError("snapshot refused")
                    program.append("do " + code + " end")
                    return until if until.startswith("rig-setup-restored") else until + " 230"

                def report(code, kind):
                    if stage == "partial":
                        program.append("do local set=params.set; params.set=function(p,id,...) "
                                       "if id=='v4_mute' then error('third write refused') end; return set(p,id,...) end; "
                                       "assert(not pcall(function() " + code + " end)); params.set=set end")
                    else:
                        program.append("do " + code + " end")
                    if stage in ("partial", "lost_ack"):
                        slot.write_bytes(b"new player sample")
                        raise norns.RigError("setup acknowledgment lost")

                def files(command, *args, **kwargs):
                    if stage == "file_backup":
                        raise norns.RigError("backup refused")
                    return shell.ssh(command, *args, **kwargs)

                publish_phase = norns.file_workload_phase
                def phase(kept, value):
                    publish_phase(kept, value)
                    if stage == "release" and value.startswith("started "):
                        slot.write_bytes(b"new player sample")
                        raise norns.RigError("release interrupted")

                with patch.object(norns, "file_workload_phase", side_effect=phase), \
                     patch.object(r.device, "lua", side_effect=lua), patch.object(r.device, "ssh", side_effect=files), \
                     patch.object(r, "report", side_effect=report), patch.object(r.device, "lua_value", return_value="high"), \
                     patch.object(r, "listen"), patch.object(r, "quiet", return_value=([], [])) as quiet, \
                     patch.object(section4, "signals", return_value={}), patch.object(section4.late, "KEPT", [(folder, slot.name)]):
                    entries = [(folder, slot.name)]
                    if stage == "success":
                        kept = section4.begin(r, files=entries)
                        program.append('assert(params:get("v2_mute")==1 and params:get("reverb_mix")==0 '
                                       'and S.voices[2].values.mute==1 and S.voices[2].active)')
                        slot.write_bytes(b"measured sample")
                        norns.put_back_files(r, kept["files"])
                    else:
                        with self.assertRaises(norns.RigError):
                            section4.filter_sends(r)
                        quiet.assert_called_once()
                        self.assertEqual(r.read_json("verdicts.json", {})["4.4"]["verdict"], judge.NOT_YET)
                        program.append('assert(params:get("v2_mute")==0 and S.voices[2].values.mute==0, "mute")\n'
                                       'assert(math.abs(params:get("reverb_mix")-0.47)<0.0001, "reverb")')
                        self.assertEqual(inode, slot.stat().st_ino)
                    expected = b"new player sample" if stage in ("partial", "lost_ack", "release") else b"player sample"
                    self.assertEqual(slot.read_bytes(), expected)
                    self.assertFalse((root / norns.RIG_AUDIO / "kept-files.active").exists())
                program.append('assert(S.voices[2].active and S.buffers[8].seconds==4, "voice or slot")\n'
                               'assert(S.undo==original_undo and S.fx_last_mix.filter==0.88, "undo or FX memory")\n'
                               'assert(silence_events==0, "player note was released")\n'
                               'assert(norns.pmap.data.reverb_mix==mapping and mapping.value==19, "mapping")')
                result = subprocess.run(["lua", "-"], input="\n".join(program), text=True, capture_output=True,
                                        cwd=os.path.join(HERE, "../.."))
                self.assertEqual(result.returncode, 0, result.stderr)

    def test_setup_keeps_the_prepared_transaction_on_an_unconfirmed_rollback(self):
        from unittest.mock import Mock, patch
        rig = Mock()
        for recovery in (OSError("socket closed"), "no restore receipt"):
            original = norns.RigError("acknowledgment lost")
            rig.report.side_effect = original
            rig.device.lua.side_effect = ["rig-kept 230", recovery]
            with patch.object(norns, "keep_files", return_value=Mock()), patch.object(norns, "file_workload_phase") as phase, \
                 patch.object(norns, "discard_unused_files") as discard, self.assertRaises(norns.RigError) as caught:
                section4.begin(rig)
            discard.assert_not_called()
            self.assertTrue(phase.call_args.args[1].startswith("prepared section4 "))
            self.assertIs(caught.exception, original)
            reason = "socket closed" if isinstance(recovery, OSError) else "restoration unconfirmed"
            self.assertIn(reason, str(caught.exception.__cause__))

    @unittest.skipUnless(shutil.which("lua"), "the Section 4 teardown fixture needs Lua")
    def test_normal_restore_requires_this_snapshot_and_keeps_recoverable_originals(self):
        from pathlib import Path
        import subprocess
        from unittest.mock import Mock, patch
        import rejudge
        import rig as rig_module

        for mode in ("success", "lost", "partial", "zero", "stale", "wrong_count", "lost_after",
                     "acoustic_failure", "data_timeout", "data_false", "arm_lost", "arm_delivered"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                r = rig_module.Rig("offline", str(root / "ledger"), results_path=str(root / "RESULTS.md"))
                slot = root / "buffers.data"
                slot.write_text("original")
                audio = root / norns.RIG_AUDIO
                audio.mkdir(parents=True)
                r.device.ssh = DeviceFiles().shell_device(folder).ssh
                # Keep one real Strata session across REPL commands and the retry.
                driver = """
arg[0]="test/run.lua"; package.path="test/?.lua;"..package.path
local h=require("helpers"); h.finish_startup(h.load_strata()); print=h.real_print
rig=dofile("test/device/driver.lua"); params:set("reverb_mix",0.47); params:set("v2_mute",0)
for line in io.lines() do
  local ok, err=pcall(assert(load(line)))
  if not ok then print("Lua error: "..tostring(err)) end
  print("end-of-response"); io.flush()
end
h.remove_tree(h.data_root)
"""
                with subprocess.Popen(["lua", "-e", driver], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                      text=True, cwd=os.path.join(HERE, "../..")) as session:
                    def execute(code):
                        session.stdin.write("assert(load(" + json.dumps(code) + "))()\n")
                        session.stdin.flush()
                        answer = []
                        for line in session.stdout:
                            if line.strip() == "end-of-response":
                                return "".join(answer)
                            answer.append(line)
                        self.fail("Lua stopped before its reply")

                    commands = []
                    def send(code, wait, until):
                        if mode.startswith("arm_") and until.startswith("rig-setup-restored"):
                            raise norns.RigError("rollback command lost")
                        if not until.startswith("rig-put"):
                            return execute(code)
                        commands.append(code)
                        if mode in ("lost", "acoustic_failure"):
                            return "connection closed"
                        if mode == "zero":
                            return until + " 0"
                        if mode == "wrong_count":
                            return until + " 1"
                        if mode == "stale":
                            return "rig-put 288\n" + code
                        if mode == "partial":
                            return execute("local f=params.set; params.set=function(p,id,...) "
                                           "if id=='reverb_mix' then error('refused') end; return f(p,id,...) end; "
                                           "local ok,err=pcall(function() " + code + " end); params.set=f; assert(ok,err)")
                        answer = execute(code)
                        return "" if mode == "lost_after" else answer

                    def report(code, kind):
                        if kind.startswith("section4-ready-") and mode.startswith("arm_"):
                            if mode == "arm_delivered":
                                execute(code)
                            raise norns.RigError("ready receipt lost")
                        if kind != "status":
                            response = execute(code)
                            self.assertIn(kind, response)

                    def measure(_, out, files):
                        self.assertIn("1/0", execute('print(params:get("v2_mute").."/"..params:get("reverb_mix"))'))
                        slot.write_text("measurement")
                        out.update(self.filter_sends_controls())
                        out["fdn"] = {"tier": "standard"}
                        out["bypass"]["returns"] = {k: {"before": -30, "bypassed": -125, "after": -30}
                                                    for k in ("delay", "reverb")}
                        if mode == "acoustic_failure":
                            out["filters"]["lowpass"]["high"] = -40

                    transaction = norns.file_transaction
                    def files(rig, action, **kwargs):
                        if action == "restore":
                            if mode == "data_timeout":
                                raise norns.RigError("timeout saving DATA")
                            if mode == "data_false":
                                return False
                        return transaction(rig, action, **kwargs)

                    with patch.object(section4, "signals", return_value={}), patch.object(late, "KEPT", [(folder, slot.name)]), \
                         patch.object(r.device, "lua", side_effect=send), patch.object(r.device, "lua_value", return_value="standard"), \
                         patch.object(r, "report", side_effect=report), patch.object(r, "listen"), \
                         patch.object(r, "quiet", return_value=([], [])), patch.object(section4.time, "sleep"), \
                         patch.object(section4, "measure_filter_sends", side_effect=measure):
                        with patch.object(norns, "file_transaction", side_effect=files):
                            if mode == "success":
                                self.assertEqual(section4.filter_sends(r), 0)
                            else:
                                with self.assertRaises(norns.RigError):
                                    section4.filter_sends(r)
                        verdict = judge.PASSED if mode == "success" else (
                            judge.FAILED if mode == "acoustic_failure" else judge.NOT_YET)
                        self.assertEqual(r.read_json("verdicts.json", {})["4.4"]["verdict"], verdict)
                        self.assertEqual(rejudge.rejudge(r, ["4.4"]), ["4.4"])
                        self.assertEqual(r.read_json("verdicts.json", {})["4.4"]["verdict"], verdict)
                        if mode == "success":
                            self.assertFalse((audio / "kept-files.active").exists())
                        else:
                            self.assertEqual((audio / "kept-files.active" / "0").read_text(), "original")
                        if mode.startswith("arm_"):
                            execute('params:set("v1_freq",333); player_freq=params:get("v1_freq")')
                            r.out = str(root / "fresh-owner")
                            Path(r.out).mkdir()
                            execute('if not rig.state().voices[2].active then toggle_voice(2) end')
                            with patch.object(r, "report", side_effect=lambda code, kind: execute(code)) as reports:
                                section16.reverb_hold(r)
                                reports.assert_not_called()
                            self.assertIn("true", execute('print(rig.state().voices[2].active)'))
                            # A different step keeping files must recover the prior
                            # parameters before it can retire their workload journal.
                            with patch.object(r.device, "lua", side_effect=lambda code, **kw: execute(code)):
                                other = norns.keep_files(r, [(folder, "other.data")])
                                norns.put_back_files(r, other)
                            self.assertIn("true/0/0.47", execute('print(tostring(params:get("v1_freq")==player_freq).."/"..'
                                                                'params:get("v2_mute").."/"..params:get("reverb_mix"))'))
                            continue
                        if mode in ("lost_after", "data_timeout", "data_false"):
                            self.assertIn("0/0.47", execute('print(params:get("v2_mute").."/"..params:get("reverb_mix"))'))
                            execute('params:set("reverb_mix",0.61)')
                        if mode != "success":
                            # Re-enter through the ordinary setup. Its new snapshot must be the player's.
                            with patch.object(r.device, "lua", side_effect=lambda code, **kw: execute(code)):
                                section4.begin(r)
                            expected = "0.61" if mode in ("lost_after", "data_timeout", "data_false") else "0.47"
                            self.assertIn("0/" + expected, execute('print(rig_kept4.v2_mute.."/"..rig_kept4.reverb_mix)'))
                        self.assertEqual(slot.read_text(), "original")
                        self.assertEqual(len(commands), 1)
                    session.stdin.close()

    def test_completed_shared_measurements_judge_cleanup_and_keep_acoustic_failures(self):
        inside = {"onsets": 60, "inside": 1.0}
        short = {"onsets": 60, "outside": 0}
        loop = {"forward": inside, "reverse": inside, "proof": dict(inside, inside=0.8),
                "spill": {"forward": {"600": 40, "1200": 32}, "reverse": {"600": 40, "300": 32}},
                "short": dict(short, forward=short, reverse=short), "escape": dict(short, outside=4)}
        variation = {"rising": {"0": 0.95, "100": 0.04}, "spread": {"0": 0.1, "12": 3.5},
                     "in_scale": {"off": 0.45, "on": 0.97}, "references": {
                         "straight_file": 0.9, "reversed_file": 0.1, "reversed_through": 0.3},
                     "quantize": {"on": {"by_take": [{"grains": 20, "in_key": 20}] * 3},
                                  "off": {"by_take": [{"grains": 20, "in_key": 8}] * 3}}}
        trials = LateStarts().observed_run()
        for scorer, clean, broken in (
                (judge.freeze_hold, self.freeze(spectral=None, tier="standard"),
                 self.freeze(spectral=None, tier="standard", synth={"clicks": 2})),
                (judge.loop_region, loop, dict(loop, forward=dict(inside, inside=0.5))),
                (judge.variation, variation, dict(variation, rising={"0": 0.2, "100": 0.9})),
                (judge.late_load_start, trials, dict(trials, faults=[["matron", "error", "player fault"]]))):
            for capture, expected in ((clean, judge.NOT_YET), (broken, judge.FAILED)):
                with self.subTest(scorer=scorer.__name__, expected=expected):
                    self.assertEqual(scorer(capture)[0], judge.PASSED if capture is clean else judge.FAILED)
                    result, detail = scorer(dict(capture, restore_error="player restoration unconfirmed"))
                    self.assertEqual(result, expected)
                    self.assertIn("player restoration unconfirmed", detail)

    def test_drift_centers_finish_with_their_own_parameter_on_partial_restore(self):
        import subprocess
        from unittest.mock import Mock
        owner = "a" * 32
        capture = Mock()
        capture.device.lua.side_effect = lambda code, wait, until: until + " 287"
        section4.restore_parameters(capture, owner, 287, started=True)
        restore = capture.device.lua.call_args.args[0]
        keep = section4.KEEP % ", ".join('["%s"] = true' % g for g in section4.GLOBALS)
        program = """
arg[0]="test/run.lua"; package.path="test/?.lua;"..package.path
local h=require("helpers"); h.finish_startup(h.load_strata()); rig=dofile("test/device/driver.lua")
local S=rig.state()
local fields={{1,"buf_pos",S.buf_pos_base},{1,"grain_pitch",S.grain_pitch_base},
              {7,"buf_pos",S.buf_pos_base},{7,"grain_pitch",S.grain_pitch_base}}
local function edit(row, base, visible)
  local id="v"..row[1].."_"..row[2]
  params:set(id,base)
  set_drifted_param(id,visible)
  return {params:get(id), row[3][row[1]]}
end
local function matches(row,wanted)
  local id="v"..row[1].."_"..row[2]
  h.assert_near(params:get(id),wanted[1],1e-9,id.." displayed")
  h.assert_near(row[3][row[1]],wanted[2],1e-9,id.." drift center")
end
local function verify()
  for completed,fail_id in ipairs({"v1_attack","v1_grain_density","v1_grain_size",
                                   "v7_grain_density","v7_grain_size","lost completion reply"}) do
    local expected,work={},{}
    for i,row in ipairs(fields) do
      local pitch=row[2]=="grain_pitch"
      expected[i]=edit(row,pitch and 1.25 or 0.22,pitch and 1.23 or 0.24)
    end
    do %s end
    do %s end
    for i,row in ipairs(fields) do work[i]=edit(row,1,0.5) end
    local set=params.set
    params.set=function(p,id,...)
      if id==fail_id then error("planted restore failure") end
      return set(p,id,...)
    end
    local ok=pcall(function() %s end)
    params.set=set
    assert(ok==(completed==6),fail_id)
    for i,row in ipairs(fields) do
      if i < completed then
        matches(row,expected[i])
        local pitch=row[2]=="grain_pitch"
        expected[i]=edit(row,pitch and 1.8 or 0.79,pitch and 1.81 or 0.81)
      else
        matches(row,work[i])
      end
    end
    do %s end
    for i,row in ipairs(fields) do matches(row,expected[i]) end
    do %s end
    for i,row in ipairs(fields) do matches(row,expected[i]) end
  end
end
local ok,err=pcall(verify); h.remove_tree(h.data_root); assert(ok,err)
""" % (keep, section4.ARM_RESTORE % owner, restore, restore, restore)
        for interpreter in ("lua", "luajit"):
            if shutil.which(interpreter):
                with self.subTest(interpreter=interpreter):
                    result = subprocess.run([interpreter, "-"], input=program, cwd=os.path.join(HERE, "../.."),
                                            text=True, capture_output=True, timeout=30)
                    self.assertEqual(result.returncode, 0, result.stderr)

    def test_completed_variation_keeps_both_cleanup_errors_and_recoverable_originals(self):
        from pathlib import Path
        from unittest.mock import Mock, patch
        import rejudge
        import rig as rig_module

        for mode in ("success", "stop", "restore", "both", "both_acoustic_failure"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                audio = root / norns.RIG_AUDIO
                audio.mkdir(parents=True)
                slot = root / "buffers.data"
                slot.write_text("player original")
                run = rig_module.Rig("offline", str(root / "ledger"), results_path=str(root / "RESULTS.md"))
                run.device.ssh = DeviceFiles().shell_device(folder).ssh
                stop_error = KeyboardInterrupt("operator interrupted")
                restore_error = TimeoutError("device timed out")
                stop_fails = mode == "stop" or mode.startswith("both")
                restore_fails = mode == "restore" or mode.startswith("both")
                attempts = []

                def report(command, kind):
                    if command == "rig.stop_all(); clear_buffer(8); rig.status()" and stop_fails:
                        raise stop_error

                def receive(command, wait, until):
                    if until == "rig-kept":
                        return "rig-kept 287"
                    self.assertTrue(until.startswith("rig-put-"))
                    attempts.append(command)
                    if restore_fails and len(attempts) == 1:
                        raise restore_error
                    return until + " 287"

                rising = 0.2 if mode == "both_acoustic_failure" else 0.95
                def quantize(_, setting, out):
                    out["quantize"][setting] = {"by_take": [{"grains": 20, "in_key": 20 if setting == "on" else 8}] * 3}
                    out["grain_hz"][setting] = []

                files = {name: name for name in ("chirps", "chirps-rev", "c4")}
                with patch.object(late, "KEPT", [(folder, slot.name)]), patch.object(run.device, "lua", side_effect=receive), \
                     patch.multiple(run, listen=Mock(), report=report, quiet=Mock(return_value=([], []))), \
                     patch.multiple(section4, signals=lambda _: files, load=lambda *_: slot.write_text("workload"),
                                    voice_plain=Mock(), sets=Mock(), take=lambda *_: (100, [[]], {}),
                                    file_rising=Mock(side_effect=[0.9, 0.1]), quantize_takes=quantize), \
                     patch.multiple(wm, frame_peaks=Mock(return_value=[]), rising_fraction=Mock(side_effect=[rising, 0.05, 0.3]),
                                    pitch_spread=Mock(side_effect=[0.1, 3.5]), in_scale_fraction=Mock(side_effect=[0.45, 0.97])), \
                     patch.object(section4.time, "sleep"):
                    if mode == "success":
                        self.assertEqual(section4.variation(run), 0)
                    else:
                        with self.assertRaises(BaseException) as caught:
                            section4.variation(run)
                        self.assertIs(caught.exception, stop_error if stop_fails else restore_error)
                        if stop_fails and restore_fails:
                            self.assertIs(caught.exception.__cause__, restore_error)
                    self.assertEqual(len(attempts), 1)
                    evidence = run.read_json("4/variation.json", {})
                    self.assertEqual(evidence["rising"]["0"], rising)
                    for failed, error in ((stop_fails, stop_error), (restore_fails, restore_error)):
                        if failed:
                            self.assertIn(str(error), evidence["restore_error"])
                    if stop_fails and restore_fails:
                        self.assertIn("slot cleanup", evidence["restore_error"])
                        self.assertIn("parameter restore", evidence["restore_error"])
                    expected = judge.PASSED if mode == "success" else (
                        judge.FAILED if mode == "both_acoustic_failure" else judge.NOT_YET)
                    self.assertEqual(run.read_json("verdicts.json", {})["4.3"]["verdict"], expected)
                    self.assertEqual(rejudge.rejudge(run, ["4.3"]), ["4.3"])
                    self.assertEqual(run.read_json("verdicts.json", {})["4.3"]["verdict"], expected)
                    if mode != "success":
                        self.assertEqual((audio / "kept-files.active" / "0").read_text(), "player original")
                        self.assertEqual(slot.read_text(), "workload")
                        # Another collector recovers the previous owner's exact snapshot first.
                        journal, = Path(run.out).glob(".kept-files-*")
                        phase, owner, token, count = journal.read_text().split()
                        self.assertEqual((phase, owner, count), ("started", "section4", "287"))
                        later = norns.keep_files(run, [])
                        self.assertEqual(len(attempts), 2)
                        for command in attempts:
                            self.assertIn('local token = "%s"' % token, command)
                        norns.put_back_files(run, later)
                    self.assertEqual(slot.read_text(), "player original")
                    self.assertFalse((audio / "kept-files.active").exists())

    def test_loop_acquisition_error_survives_a_failed_restore(self):
        from unittest.mock import Mock, patch
        source = OSError("original loop load failed")
        restore = norns.RigError("loop restoration unconfirmed")
        with patch.multiple(section4, signals=lambda _: {"tones": "tone"}, begin=lambda *_: {},
                            load=Mock(side_effect=source), end=Mock(side_effect=restore)):
            with self.assertRaises(OSError) as caught:
                section4.loop_region(Mock(this_run=Mock(return_value={})))
        self.assertIs(caught.exception, source)
        self.assertIs(caught.exception.__cause__, restore)

    def test_loop_restore_and_console_errors_still_publish_the_current_observations(self):
        from unittest.mock import Mock, patch
        import rejudge
        import rig as rig_module
        with tempfile.TemporaryDirectory() as tmp:
            r = rig_module.Rig("offline", tmp, results_path=os.path.join(tmp, "RESULTS.md"))
            for broken in (False, True):
                good = {"onsets": 60, "tones": {"600": 60}, "inside": 1.0}
                bad = {"onsets": 60, "tones": {"600": 30}, "inside": 0.5}
                rows = [bad if broken else good, good, bad, good, good] + [bad] * section4.ESCAPE_TAKES
                with patch.multiple(section4, signals=lambda _: {"tones": "tone"}, begin=lambda _: {}, load=lambda *a: [16],
                                    sets=Mock(), voice_plain=Mock(), take=lambda *a: (100, [[]], {}),
                                    onset_tones=Mock(side_effect=rows), tone_bands=lambda *a: {"300": 30, "600": 40, "1200": 30},
                                    end=Mock(side_effect=norns.RigError("restore lost") if broken else None)), \
                     patch.multiple(r, listen=Mock(), report=Mock(), quiet=Mock(return_value=([], []),
                                    side_effect=OSError("console lost") if broken else None)), \
                     patch.object(r.device, "lua_value", return_value="0.25"), patch.object(section4.time, "sleep"):
                    if broken:
                        with self.assertRaisesRegex(norns.RigError, "restore lost"):
                            section4.loop_region(r)
                    else:
                        section4.loop_region(r)
                verdict = judge.FAILED if broken else judge.PASSED
                self.assertEqual(r.read_json("verdicts.json", {})["4.2"]["verdict"], verdict)
                rejudge.rejudge(r, ["4.2"])
                self.assertEqual(r.read_json("verdicts.json", {})["4.2"]["verdict"], verdict)
            evidence = r.read_json("4/loop-region.json", {})
            self.assertEqual(evidence["forward"]["inside"], 0.5)
            self.assertIn("console lost", str(evidence))
            self.assertIn("restore lost", str(evidence))

    def test_section16_refuses_the_shared_snapshot_command_echo_after_an_ownership_error(self):
        from unittest.mock import Mock
        r = Mock(out="/tmp/offline", host="offline")
        r.device.lua.side_effect = lambda code, **kwargs: code + "\nLua error: Section 4 restoration outstanding"
        with self.assertRaisesRegex(RuntimeError, "params were not kept"):
            section16.begin(r)
        r.report.assert_not_called()

    def filter_sends_controls(self):
        return {"filters": {"lowpass": {"low": -40.0, "mid": -50.0, "high": -80.0},
                           "highpass": {"low": -85.0, "mid": -50.0, "high": -42.0},
                           "bandpass": {"low": -70.0, "mid": -45.0, "high": -72.0},
                           "off": {"low": -50.0, "mid": -51.0, "high": -49.0}},
               "sends": {"1": {"delay": -30.0, "delay_off": -140.0, "reverb": -33.0, "reverb_off": -140.0},
                         "7": {"delay": -31.0, "delay_off": -140.0, "reverb": -34.0, "reverb_off": -140.0}},
               "bypass": {"clicks": 0, "control_clicks": 0, "toggles": 4},
               "fdn": {"tier": "high", "ringing_db": 8.0, "proof_ringing_db": 25.0}}

    def test_4_4_filters_sends_bypass_and_the_fdn(self):
        out = self.filter_sends_controls()
        # the FDN's proof never rang and the bypass toggles were never shown to act (review findings 1, 10):
        # NOT YET, the filter and sends judged in the text
        verdict, what = judge.filter_sends(out)
        self.assertEqual(verdict, "NOT YET", what)
        self.assertIn("judged: lowpass", what)
        self.assertIn("not yet: the FDN's tail", what)
        self.assertIn("the bypass toggles", what)
        self.assertIn("voice 7: delay -31.0 dB, reverb -34.0 dB", what)
        # each return's level with the dry at 0: before the bypass, bypassed (after its fade) and lifted again
        returns = {"delay": {"before": -40.0, "bypassed": -150.0, "after": -41.0},
                   "reverb": {"before": -45.0, "bypassed": -150.0, "after": -44.0}}
        tail = {"seconds": 1.7, "rms_db": -56, "frame_db": [-56] * 8, "ringing_db": 8}
        stereo = {"start_s": 1.3, "channels": [tail, tail]}
        fdn = dict(out["fdn"], proof_kind="rings", tails=[stereo] * 3,
                   proof_tail={"start_s": 1.3, "channels": [dict(tail, ringing_db=25)] * 2})
        proven = dict(out, fdn=fdn, bypass=dict(out["bypass"], returns=returns))
        self.assertEqual(judge.filter_sends(proven)[0], "PASSED", judge.filter_sends(proven)[1])
        self.assertIn("delay's return -40.0 dB, bypassed -150.0 dB, lifted -41.0 dB", judge.filter_sends(proven)[1])
        self.assertEqual(judge.filter_sends(dict(proven, fdn={}))[0], "NOT YET")
        for broken in (dict(tail, seconds=0), dict(tail, rms_db=-150),
                       dict(tail, frame_db=[-150] * 7 + [-22]), dict(tail, frame_db=[])):
            partial = dict(stereo, channels=[tail, broken])
            with self.subTest(broken=broken):
                self.assertEqual(judge.filter_sends(dict(proven, fdn=dict(fdn, tails=[stereo, stereo, partial])))[0],
                                 "NOT YET")
        for changes in ({"tails": [stereo] * 2}, {"proof_tail": None}, {"tails": [tail] * 3},
                        {"proof_tail": dict(tail, ringing_db=25)}):
            self.assertEqual(judge.filter_sends(dict(proven, fdn=dict(fdn, **changes)))[0], "NOT YET")
        self.assertEqual(judge.filter_sends(dict(proven, fdn=dict(fdn, tails=[tail, tail, dict(tail, ringing_db=21)])))[0],
                         "FAILED")
        missing_proof = {"tier": "high", "tails": [dict(stereo, channels=[tail, dict(tail, ringing_db=22)])]}
        self.assertEqual(judge.filter_sends(dict(proven, fdn=missing_proof))[0], "FAILED")
        # a step's own "acted" is no evidence: the levels decide
        told = dict(out, fdn=dict(out["fdn"], proof_kind="rings"), bypass=dict(out["bypass"], acted=True))
        self.assertEqual(judge.filter_sends(told)[0], "NOT YET")
        for name, broken in (("a bypass that leaves its return sounding", {"bypassed": -60.0}),
                             ("a return that does not come back", {"after": -150.0}),
                             ("a return that comes back 7 dB down", {"after": -52.0}),
                             ("a return silent before the bypass", {"before": -150.0})):
            bad = dict(returns, reverb=dict(returns["reverb"], **broken))
            verdict, what = judge.filter_sends(dict(proven, bypass=dict(proven["bypass"], returns=bad)))
            self.assertEqual(verdict, "FAILED", name)
            self.assertIn("did not silence and bring back", what, name)
        missing = dict(proven, bypass=dict(proven["bypass"], returns={"delay": returns["delay"]}))
        self.assertEqual(judge.filter_sends(missing)[0], "NOT YET")
        for key, value in (("filters", dict(out["filters"], lowpass={"low": -50.0, "mid": -50.0, "high": -50.0})),
                           ("sends", dict(out["sends"], **{"7": dict(out["sends"]["7"], reverb=-140.0)})),
                           ("bypass", {"clicks": 2, "control_clicks": 0, "toggles": 4, "returns": returns}),
                           ("fdn", {"tier": "high", "ringing_db": 22.0, "proof_ringing_db": 25.0,
                                    "proof_kind": "rings"})):
            self.assertEqual(judge.filter_sends(dict(proven, **{key: value}))[0], "FAILED", key)
        self.assertIn("blind", judge.filter_sends(dict(proven, fdn={"tier": "high", "ringing_db": 8.0,
                                                                     "proof_ringing_db": 9.0,
                                                                     "proof_kind": "rings"}))[1])
        self.assertIn("blind", judge.filter_sends(dict(out, filters=dict(
            out["filters"], off={"low": -40.0, "mid": -50.0, "high": -80.0})))[1])


    def test_4_4_public_partial_capture_replaces_the_previous_pass(self):
        from unittest.mock import Mock, patch
        import rig as rig_module
        import rejudge

        source_tail = section4.fdn_tail
        for failure, flat, restore_error, verdict in (
                (None, False, False, judge.PASSED),
                (None, False, True, judge.NOT_YET),
                ("marker", True, True, judge.FAILED),
                ("marker", False, False, judge.NOT_YET),
                ("remove", False, False, judge.NOT_YET),
                ("wait", False, False, judge.NOT_YET)):
            with self.subTest(failure=failure, flat=flat), tempfile.TemporaryDirectory() as folder:
                fixture = self.filter_sends_controls()
                r = rig_module.Rig("offline.invalid", folder)
                stereo = {"start_s": 1.3, "channels": [
                    {"seconds": 1.7, "rms_db": -56, "ringing_db": 8, "frame_db": [-56] * 8}] * 2}
                proof = dict(stereo, channels=[dict(c, ringing_db=25) for c in stereo["channels"]])
                fixture["fdn"].update(tails=[stereo] * 3, proof_kind="rings", proof_tail=proof)
                levels = {"before": -40, "bypassed": -150, "after": -40}
                fixture["bypass"]["returns"] = {effect: levels for effect in judge.BYPASS_EFFECTS}
                r.save_json("4", "filter-sends", fixture)
                r.verdict("4.4", *judge.filter_sends(fixture), evidence="4/filter-sends.json")

                failed_name = "fdn-ringing_db-3"
                old_wav = r.evidence_path("4", failed_name + ".wav")
                with open(old_wav, "wb") as f:
                    f.write(b"previous capture")
                summary = {"channels": [{"clicks": []}] * 2}

                def take(_, seconds, name):
                    if name.startswith("filter-"):
                        value = fixture["filters"][name[7:]]
                        if name == "filter-lowpass" and flat:
                            value = dict(value, low=value["high"])
                    elif name.startswith("send-"):
                        _, voice, key = name.split("-")
                        value = fixture["sends"][voice][key]
                    elif name == "bypass-control":
                        value = None
                    else:
                        value = levels[name.split("-")[-1]]
                    return 48000, [value], summary

                def fdn(rig, name, *args, **kwargs):
                    if name == failed_name and failure:
                        return source_tail(rig, name, *args, **kwargs)
                    return proof if "proof" in name else stereo

                def record_start(seconds, name):
                    proc = Mock()
                    if name == failed_name and failure == "wait":
                        proc.wait.side_effect = TimeoutError("recorder wait failed")
                    return dict(name=name, seconds=seconds, remote=name, started=0, process=proc)

                finish = r.record_finish
                def record_finish(handle, *args, **kwargs):
                    if handle["name"] == "bypass-toggles":
                        return None, summary
                    return finish(handle, *args, **kwargs)

                def fetch(remote, local):
                    with open(local, "wb") as f:
                        f.write(b"current capture")

                restore = Mock(side_effect=OSError("restore refused") if restore_error else None)
                with patch.multiple(section4, begin=lambda _: {}, end=restore, load=Mock(), take=take,
                                    signals=lambda _: dict(noise="noise", c4="c4"), fdn_tail=fdn,
                                    per_hz_bands=lambda samples, rate: samples, level_db=lambda c, rate: c[0]), \
                     patch.multiple(r, listen=Mock(), quiet=Mock(return_value=([], [])), report=Mock(),
                                    record_start=record_start, record_finish=record_finish), \
                     patch.multiple(r.device, lua_value=Mock(return_value="high"), sc=Mock(return_value=""),
                                    fetch=fetch, ssh=Mock(side_effect=OSError("rm refused") if failure == "remove" else None)), \
                     patch.object(section4.time, "sleep"):
                    if failure:
                        with self.assertRaisesRegex(norns.RigError, failed_name):
                            section4.filter_sends(r)
                    elif restore_error:
                        with self.assertRaisesRegex(OSError, "restore refused"):
                            section4.filter_sends(r)
                    else:
                        section4.filter_sends(r)
                    r.quiet.assert_called_once()
                    restore.assert_called_once()
                current = r.read_json("4/filter-sends.json", {})
                self.assertEqual(r.read_json("verdicts.json", {})["4.4"]["verdict"], verdict)
                rejudge.rejudge(r, "4.4")
                self.assertEqual(r.read_json("verdicts.json", {})["4.4"]["verdict"], verdict)
                self.assertEqual(len(current["fdn"]["tails"]), 2 if failure else 3)
                if failure:
                    failed = current["fdn"]["failed_take"]
                    self.assertEqual(failed["name"], failed_name)
                    if failure == "wait":
                        self.assertNotIn("wav", failed)
                    else:
                        self.assertEqual(failed["wav"], failed_name + ".wav")
                        with open(old_wav, "rb") as f:
                            self.assertEqual(f.read(), b"current capture")
                    if restore_error:
                        self.assertIn("restore refused", str(current["acquisition_errors"]))

    def test_4_4_partial_measurements_can_show_a_failure(self):
        cases = [
            ({"filters": {"lowpass": {"low": -50, "high": -50}}}, "lowpass"),
            ({"sends": {"1": {"delay_off": -30}}}, "-30.0 dB at 0"),
            ({"sends": {"3": {"delay_off": -35}}}, "voice 3"),
            ({"sends": {"7": {"reverb": -150}}}, "reverb"),
            ({"bypass": {"clicks": 2, "control_clicks": 0, "toggles": 4}}, "clicks"),
            ({"bypass": {"returns": {"delay": {"before": -150}}}}, "delay"),
            ({"bypass": {"returns": {"delay": {"before": -40, "after": -70}}}}, "delay"),
        ]
        for partial, part in cases:
            verdict, detail = judge.filter_sends(partial)
            self.assertEqual(verdict, judge.FAILED, detail)
            self.assertIn(part, detail)

    def test_4_4_reads_the_measured_fdn_score_before_formatting(self):
        from unittest.mock import patch

        def acquired(score):
            def measure(samples, rate, evidence):
                evidence["frame_db"] = [-30] * 8
                return score

            with patch.object(wm, "tail_ringing", side_effect=measure):
                return section4.tail_reading([0.04, -0.04] * 850, 1000)

        def replay(trial, proof, *, other=None, bypass_clicks=0):
            out = self.filter_sends_controls()
            out["bypass"]["returns"] = {name: {"before": -40, "bypassed": -150, "after": -40}
                                        for name in judge.BYPASS_EFFECTS}
            out["bypass"]["clicks"] = bypass_clicks
            clean = acquired(8)
            record = {"start_s": 1.0, "channels": [clean, trial]}
            out["fdn"] = {"tier": "high", "proof_kind": "rings", "tails": [record] * 3,
                          "proof_tail": {"start_s": 1.0, "channels": [acquired(22), proof]}}
            if other:
                out["fdn"]["tails"][-1] = dict(record, channels=[clean, other])
            return judge.filter_sends(json.loads(json.dumps(out)))

        for score, ordinary, calibration in ((14.999506047934457, judge.PASSED, judge.FAILED),
                                             (15.0, judge.FAILED, judge.PASSED),
                                             (15.000494, judge.FAILED, judge.PASSED)):
            with self.subTest(score=score):
                measured = acquired(score)
                self.assertEqual(json.loads(json.dumps(measured))["ringing_db"], score)
                status, text = replay(measured, acquired(22))
                self.assertEqual(status, ordinary, text)
                if score != 15:
                    self.assertIn("<15 dB" if score < 15 else ">15 dB", text)
                self.assertEqual(replay(acquired(8), measured)[0], calibration)

        rounded = {"seconds": 1.7, "rms_db": -30, "frame_db": [-30] * 8, "ringing_db": 15.0}
        for ordinary, proof in ((rounded, acquired(22)), (acquired(8), rounded)):
            status, text = replay(ordinary, proof)
            self.assertEqual(status, judge.NOT_YET, text)
            self.assertIn("rounded", text)
        self.assertEqual(replay(rounded, acquired(22), other=acquired(15))[0], judge.FAILED)
        self.assertEqual(replay(rounded, acquired(22), bypass_clicks=1)[0], judge.FAILED)
        self.assertEqual(replay(dict(rounded, seconds=0), acquired(22))[0], judge.NOT_YET)
        # Before per-channel readings, these same two scores were saved as rounded left-only scalars.
        out = self.filter_sends_controls()
        out["fdn"].update(proof_kind="rings", ringing_db=15, proof_ringing_db=15)
        status, text = judge.filter_sends(out)
        self.assertEqual(status, judge.NOT_YET, text)
        self.assertIn("left FDN tail was rounded", text)
        self.assertIn("left FDN ringing proof was rounded", text)

    def test_4_4_stereo_fdn_start_is_a_nonnegative_number(self):
        import rejudge
        replay = next(rule for item, _, rule in rejudge.ENTRIES if item == "4.4")
        out = self.filter_sends_controls()
        out["bypass"]["returns"] = {name: {"before": -40, "bypassed": -150, "after": -40}
                                    for name in judge.BYPASS_EFFECTS}
        tail = {"seconds": 1.7, "rms_db": -30, "frame_db": [-30] * 8, "ringing_db": 12}
        clean = {"start_s": 1.5, "channels": [tail, tail]}
        proof = dict(clean, channels=[dict(tail, ringing_db=25)] * 2)
        left_ring = dict(clean, channels=[dict(tail, ringing_db=16.04), tail])
        right_ring = dict(clean, channels=[tail, dict(tail, ringing_db=17)])

        def check(trials, control, expected, detail):
            out["fdn"] = {"tier": "high", "proof_kind": "rings", "tails": trials, "proof_tail": control}
            live = judge.filter_sends(out)
            archived = replay(None, json.loads(json.dumps(out)))
            self.assertEqual(live, archived)
            self.assertEqual(live[0], expected, live[1])
            self.assertIn(detail, live[1])

        for start in (0, 0.0, 2.25):
            with self.subTest(start=repr(start)):
                check([clean, clean, dict(left_ring, start_s=start)], dict(proof, start_s=start),
                      judge.FAILED, "the left FDN tail rings")
                check([clean] * 3, dict(proof, start_s=start), judge.PASSED, "right ringing proof")

        invalid_starts = (True, False, None, "0", -1, math.nan, math.inf, -math.inf, 10**400)
        for timing in [{}] + [{"start_s": value} for value in invalid_starts]:
            with self.subTest(timing=timing):
                unread = dict(timing, channels=left_ring["channels"])
                check([clean, clean, unread], proof, judge.NOT_YET, "left FDN return needs three")
                check([unread, right_ring, clean], proof, judge.FAILED, "the right FDN tail rings")
                check([clean] * 3, dict(timing, channels=proof["channels"]),
                      judge.NOT_YET, "right FDN return needs an audible ringing proof")

    def test_4_4_nonfinite_fdn_measurements_live_and_archived(self):
        import rejudge
        replay = next(rule for item, _, rule in rejudge.ENTRIES if item == "4.4")
        out = self.filter_sends_controls()
        out["bypass"]["returns"] = {name: {"before": -40, "bypassed": -150, "after": -40}
                                    for name in judge.BYPASS_EFFECTS}
        tail = {"seconds": 1.7, "rms_db": -30, "frame_db": [-30] * 8, "ringing_db": 8,
                "ringing_db_unrounded": True}
        stereo = {"start_s": 1.25, "channels": [tail, tail]}
        proof = dict(stereo, channels=[dict(tail, ringing_db=22)] * 2)
        clean = {"tier": "high", "proof_kind": "rings", "tails": [stereo] * 3, "proof_tail": proof}

        def check(fdn, expected, detail):
            evidence = dict(out, fdn=fdn)
            archived = json.loads(json.dumps(evidence))
            for verdict, text in (judge.filter_sends(evidence), replay(None, archived)):
                self.assertEqual(verdict, expected, text)
                self.assertIn(detail, text)

        def replace(record, channel, **fields):
            channels = list(record["channels"])
            channels[channel] = dict(channels[channel], **fields)
            return dict(record, channels=channels)

        for channel, side in enumerate(("left", "right")):
            for bad in (float("nan"), float("inf"), float("-inf")):
                invalid = replace(stereo, channel, ringing_db=bad)
                ringing = replace(stereo, channel, ringing_db=22)
                with self.subTest(side=side, bad=bad):
                    check(dict(clean, tails=[stereo, invalid, stereo]), judge.NOT_YET,
                          f"the {side} FDN return needs three")
                    check(dict(clean, proof_tail=replace(proof, channel, ringing_db=bad)), judge.NOT_YET,
                          f"the {side} FDN return needs an audible ringing proof")
                    for tails in ([invalid, ringing, stereo], [ringing, invalid, stereo]):
                        check(dict(clean, tails=tails), judge.FAILED, f"the {side} FDN tail rings")
                    other_side = ("right", "left")[channel]
                    other = replace(stereo, 1 - channel, ringing_db=22)
                    check(dict(clean, tails=[invalid, other, stereo]), judge.FAILED,
                          f"the {other_side} FDN tail rings")
                    for key, value in (("seconds", bad), ("rms_db", bad), ("frame_db", [-30] * 7 + [bad])):
                        check(dict(clean, proof_tail=replace(proof, channel, **{key: value})), judge.NOT_YET,
                              f"the {side} FDN return needs an audible ringing proof")

        # A pre-stereo scalar can establish a fault only when its score was measured.
        for bad in (float("nan"), float("inf"), float("-inf")):
            with self.subTest(summary=bad):
                check(dict(tier="high", proof_kind="rings", ringing_db=bad, proof_ringing_db=bad),
                      judge.NOT_YET, "left FDN return needs")
                check(dict(tier="high", proof_kind="rings", ringing_db=22, proof_ringing_db=bad),
                      judge.FAILED, "the left FDN tail rings")
                check(dict(tier="high", proof_kind="rings", ringing_db=bad, proof_ringing_db=8),
                      judge.FAILED, "the left proof did not read as ringing")

    def test_4_4_ringing_checks_each_return_in_the_same_burst_window(self):
        from unittest.mock import Mock, patch
        rate = 16000
        burst = sine(241, 1, amp=0.24, rate=rate)
        # The quieter side has no opening burst; it must use the same window as its partner.
        diffuse = burst + noise(3, amp=0.04, seed=31, rate=rate)
        ringing = [0.] * rate + sine(1250, 3, amp=0.04, rate=rate)
        silent = [0.] * len(diffuse)
        def collect(channels):
            with tempfile.TemporaryDirectory() as folder, patch.object(section4.time, "sleep"):
                path = os.path.join(folder, "return.wav")
                wm.write_wav(path, rate, channels)
                rig = Mock()
                rig.record_finish.return_value = path, {}
                rig.device.sc.side_effect = lambda code, wait, until: until
                reading = section4.fdn_tail(rig, "return")
                self.assertTrue(os.path.isfile(path), "keep the raw stereo acquisition")
                return reading
        def verdict(tails, proof):
            out = self.filter_sends_controls()
            out["bypass"]["returns"] = {name: {"before": -40, "bypassed": -150, "after": -40}
                                        for name in judge.BYPASS_EFFECTS}
            out["fdn"] = {"tier": "high", "proof_kind": "rings", "tails": tails, "proof_tail": proof}
            return judge.filter_sends(json.loads(json.dumps(out)))
        proof_channel = burst + ringing[rate:]
        proof = collect([proof_channel, proof_channel])
        clean = collect([diffuse, diffuse])
        self.assertEqual(verdict([clean] * 3, proof)[0], judge.PASSED)
        for pair in ([diffuse, ringing], [ringing, diffuse]):
            trial = collect(pair)
            result, what = verdict([clean, clean, trial], proof)
            self.assertEqual(result, judge.FAILED, what)
            self.assertAlmostEqual(trial["start_s"], 1.3)
            self.assertEqual([c["seconds"] for c in trial["channels"]], [1.7, 1.7])
        self.assertEqual(verdict([trial], None)[0], judge.FAILED)
        # A clipped opening can still leave two audible, apparently diffuse tails.
        overloaded = diffuse.copy()
        overloaded[rate // 2] = 1.0
        hot = collect([diffuse, overloaded])
        self.assertAlmostEqual(hot["channels"][0]["capture_peak_db"], wm.db(0.24), places=2)
        self.assertAlmostEqual(hot["channels"][1]["capture_peak_db"], 0.0, places=2)
        self.assertEqual(verdict([hot] * 3, proof)[0], judge.NOT_YET)
        self.assertEqual(verdict([clean] * 3, collect([proof_channel, overloaded]))[0], judge.NOT_YET)
        quiet = collect([burst + [x * .001 for x in ringing[rate:]], proof_channel])
        self.assertIsNone(quiet["channels"][0]["ringing_db"])
        self.assertEqual(verdict([clean] * 3, quiet)[0], judge.NOT_YET)
        partial = collect([diffuse, silent])
        self.assertEqual(verdict([partial] * 3, proof)[0], judge.NOT_YET)
        self.assertEqual(verdict([clean] * 3, collect([proof_channel, silent]))[0], judge.NOT_YET)
        self.assertEqual(verdict([clean] * 3, collect([proof_channel, diffuse]))[0], judge.FAILED)

    def test_4_4_keeps_the_failed_acquisition_and_reports_the_source_error(self):
        from unittest.mock import Mock, patch
        for missing_reply, cleanup_fails in ((False, False), (False, True), (True, False)):
            with self.subTest(missing_reply=missing_reply, cleanup_fails=cleanup_fails):
                rig = Mock()
                error = ConnectionRefusedError("SC socket refused")
                if missing_reply:
                    rig.device.sc.return_value = ""
                else:
                    rig.device.sc.side_effect = error
                if cleanup_fails:
                    rig.record_finish.side_effect = OSError("fetch failed")
                with patch.object(section4.time, "sleep"), self.assertRaises(
                        norns.RigError if missing_reply else ConnectionRefusedError) as caught:
                    section4.fdn_tail(rig, "trial")
                if not missing_reply:
                    self.assertIs(caught.exception, error)
                rig.record_finish.assert_called_once_with(rig.record_start.return_value, section4.SECTION,
                                                          keep=True, analyze=False)

    def test_4_4_ringing_needs_a_measurable_tail_after_the_burst(self):
        rate = 8000
        for samples in ([], [0.] * (6 * rate), [0.1] * rate + [0.] * (4 * rate)):
            start = section4.burst_tail_start([samples, samples], rate)
            if start is not None:
                self.assertIsNone(section4.tail_reading(samples[start:], rate)["ringing_db"])
            else:
                self.assertFalse(any(samples))

    def test_4_4_ringing_needs_distributed_sound_in_the_fft_frames(self):
        # The recorder has a full 1.7 s, but all its energy is in a single short packet.
        for start in (1000, 8900):
            for packet in ([0.8], noise(.005, seed=42)):
                tail = [0.] * int(1.7 * RATE)
                tail[start:start + len(packet)] = packet
                self.assertGreater(wm.passage_db(tail), wm.MEASURABLE_DB)
                self.assertIsNone(wm.tail_ringing(tail, RATE))

def decaying(seconds, start_s, rt60_s, freq=300.0, amp=0.2):
    """A steady tone that from start_s decays 60 dB every rt60_s."""
    out = []
    for n, x in enumerate(sine(freq, seconds, amp=amp)):
        t = n / RATE - start_s
        out.append(x * (10 ** (-3 * t / rt60_s) if t > 0 else 1.0))
    return out


class Section12(unittest.TestCase):
    def capture(self, seconds=16):
        period = 1 / 24
        times = [10.010 + i * period for i in range(75)]
        return dict(
            model="Raspberry Pi 4 Model B Rev 1.5",
            tier="high",
            seconds=seconds,
            slot=8,
            rate=48000,
            frames=48000 * seconds,
            loaded_seconds=seconds,
            before=[6, 17],
            after=[7, 17],
            poll=(7 * 2) * 8 + 7,
            began=105,
            ended=106,
            was_active=True,
            prior_candidates=False,
            candidates=3,
            xruns=0,
            reference_xruns=0,
            console_complete=True,
            console_faults=[],
            marks=[10.5, 11.5, 11.75, 12.75],
            sent=[105, 106, 106.25, 107.25],
            bridges=[[104.499, 10, 104.501], [107.999, 13.5, 108.001]],
            hits=times,
            drift_stimulus={"base": 0.05, "shape": "up", "rate": 1, "depth": 50, "offset": 0, "tick_hz": 48},
            updates=[[10.010 + i / 48, 0.025 + (i % 48) / 48 * 0.05] for i in range(300)],
            restored=True,
        )

    def receipt_capture(self, seconds=16):
        run = self.capture(seconds)
        # Same-host Unix time, microsecond matron resolution. The OSC marker
        # can arrive after a musical event that actually fell inside the pass.
        offset = 1796000000.0
        edges = [10.5, 11.5, 11.75, 12.75]
        run.update(clock_source="linux-realtime", began=offset+edges[0], ended=offset+edges[1],
                   reference_began=offset+edges[2], reference_ended=offset+edges[3],
                   sent=[offset+t for t in edges])
        rows = [("hit", t, 0) for t in run.pop("hits")]
        rows += [("update", t, v) for t, v in run.pop("updates")]
        rows += [(phase, t+0.012, 0) for phase, t in zip(("analysis-start", "analysis-end", "reference-start", "reference-end"), edges)]
        rows.sort(key=lambda r: r[1])
        # Different musical commands may be adjacent in one engine burst.
        receipts = []
        previous = 0
        for kind, t, value in rows:
            t = max(t, previous+0.00002)
            receipts.append([kind, offset+t-0.000002, t, offset+t+0.000002, value])
            previous = t
        run.pop("marks")
        run.pop("bridges")
        run.update(receipts=receipts, receipt_count=len(receipts))
        return run

    def test_local_receipts_qualify_the_editor_and_equal_reference_on_the_actual_command_clock(self):
        import section12
        expected = section12.inspect_trial(self.capture(), 16)
        run = self.receipt_capture()
        result = section12.inspect_trial(run, 16)
        self.assertEqual(result["state"], "measured", result)
        for phase in ("analysis", "reference"):
            for stream in ("hits", "updates"):
                self.assertEqual(result[phase][stream]["events"], expected[phase][stream]["events"])
                self.assertEqual(result[phase][stream]["missed_periods"], 0)
        dropped = next(r for r in run["receipts"] if r[0]=="update" and 10.7 < r[2] < 10.8)
        run["receipts"].remove(dropped)
        run["receipt_count"] -= 1
        self.assertEqual(section12.inspect_trial(run, 16)["analysis"]["updates"]["missed_periods"], 1)

    def test_local_receipts_withhold_ambiguous_or_incomplete_clock_assignments(self):
        import section12
        run = self.receipt_capture()
        for fault in ("boundary", "missing end", "inconsistent clocks", "short reference", "truncated", "wrong version"):
            with self.subTest(fault=fault):
                data = json.loads(json.dumps(run))
                if fault=="boundary":
                    next(r for r in data["receipts"] if r[0]=="update" and r[2] > 10.5)[1] = data["began"]
                elif fault=="missing end":
                    data["receipts"] = [r for r in data["receipts"] if r[0]!="analysis-end"]
                    data["receipt_count"] -= 1
                elif fault=="inconsistent clocks":
                    data["receipts"][-1][2] += 0.003
                elif fault=="short reference":
                    data["reference_ended"] -= 0.1
                elif fault=="truncated":
                    data["receipt_count"] += 1
                elif fault=="wrong version":
                    data["clock_source"] = "unknown"
                result = section12.inspect_trial(data, 16)
                self.assertEqual(result["state"], "incomplete")
                self.assertEqual(result["elapsed_s"], 1)
                self.assertNotIn("analysis", result)

    @unittest.skipUnless(shutil.which("lua"), "the fixture stimulus needs Lua")
    def test_1546_real_fixture_emits_drift_across_full_cycles_and_detects_one_lost_command(self):
        import section12
        import subprocess

        program = (
            """
arg[0]='test/run.lua'
package.path='test/?.lua;'..package.path
local h=require('helpers')
local c=h.load_strata()
h.finish_startup(c)
local rig=dofile('test/device/driver.lua')
rig.stop_all()
do
"""
            + section12.KEEP.replace("PATH", "_path.audio..'rig/stimulus.wav'")
            + """
end
do
"""
            + section12.SETUP
            + """
end
local S,slot=rig.state(),rig_onset.slot
local function announce(seconds)
  c.polls.fire('bufferState',c.polls.buffer_state_value(slot,S.buffers[slot].loads_sent,seconds))
end
if S.buffers[slot].awaiting_zero then announce(0) end
announce(16)
osc.send_crone=function() end
_norns=_norns or {}
_norns.audio_get_xrun_count=function() return 0 end
do
"""
            + section12.MEASURE.replace("DEADLINE", "90")
            + """
end
c.clear_engine_calls()
local hz=rig.state().lib.lfos.LFO.step_hz
local trace={}
for i=1,6*hz do
  if i==hz+4 then
    assert(S.lib.slices.analyzing(slot))
    local f=assert(io.open(S.lib.scenes.scene_data_dir..'buf'..slot..'.onsets','w'))
    f:write(('strata-onsets 1\\nslot %d\\nframes 768000\\nrate 48000\\nonsets 4000\\nstrengths 0.6\\n'):format(slot))
    f:close()
    c.polls.fire('bufferOnsets',16+slot-1)
  end
  if i==4*hz then c.lose_engine_call('setMasterDrift') end
  c.clock.run_for(1/hz)
  for _,call in ipairs(c.engine_calls) do
    if call.name=='setMasterDrift' then trace[#trace+1]={i/hz,call.args[1]} end
  end
  c.clear_engine_calls()
end
local captured=rig_onset.reading
assert(captured.ended and #captured.sent==4 and captured.candidates==1)
assert(captured.sent[3]<=captured.reference_began and captured.reference_ended<=captured.sent[4])
assert(captured.reference_ended-captured.reference_began+1e-9>=captured.ended-captured.began)
h.real_print(rig.encode_json({trace=trace,stimulus=rig_onset.reading.drift_stimulus,lost=#c.lost_engine_calls,hz=hz}))
h.remove_tree(h.data_root)
"""
        )
        run = subprocess.run(
            ["lua", "-"],
            cwd=os.path.join(HERE, "..", ".."),
            input=program,
            text=True,
            capture_output=True,
            timeout=30,
            env=screens.lua_environment(),
        )
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        data = json.loads(run.stdout)
        times, values = zip(*data["trace"])
        self.assertGreater(min(values), 0)
        self.assertLess(max(values), 0.1)
        self.assertLess(min(values), data["stimulus"]["base"])
        self.assertGreater(max(values), data["stimulus"]["base"])
        self.assertEqual(data["lost"], 1)
        healthy = section12.intervals(times, 1.1, 3.1, 1 / data["hz"])
        lost = section12.intervals(times, 3.1, 5.1, healthy["median_gap_s"])
        calibrated = {"drift_stimulus": data["stimulus"]}
        period = section12.drift_period(calibrated, [0, 0, 0, 0.1], [row for row in data["trace"] if row[0] < 3.5])
        self.assertAlmostEqual(period, 1 / data["hz"])
        self.assertIsNone(section12.drift_period(calibrated, [0, 0, 0, 2.1], data["trace"]))
        self.assertEqual(healthy["missed_periods"], 0)
        self.assertEqual(lost["missed_periods"], 1)
        self.assertGreaterEqual(sum(a > data["stimulus"]["base"] > b for a, b in zip(values, values[1:])), 4)

    def test_1546_clipped_or_unverified_calibration_keeps_the_time_but_cannot_estimate_lost_updates(self):
        import section12

        for mode in ("legacy", "clipped", "incomplete", "dropped"):
            with self.subTest(mode=mode):
                trial = self.capture()
                if mode == "legacy":
                    trial.pop("drift_stimulus", None)
                elif mode == "clipped":
                    trial["updates"] = [[t, min(0.1, v + 0.05)] for t, v in trial["updates"]]
                elif mode == "incomplete":
                    trial["updates"] = [row for row in trial["updates"] if row[0] < trial["marks"][3] + 0.3]
                else:
                    trial["updates"] = [row for row in trial["updates"] if not 13.7 < row[0] < 14]
                result = section12.inspect_trial(trial, 16)
                self.assertEqual(result["state"], "incomplete")
                self.assertEqual(result["elapsed_s"], 1)
                self.assertIsNone(result["analysis"]["updates"]["missed_periods"])
                self.assertGreater(result["analysis"]["updates"]["max_gap_s"], 0)
                self.assertEqual(result["analysis"]["hits"]["missed_periods"], 0)

    def test_chronological_capture_reports_ranges_and_separate_pi_durations(self):
        import section12

        for seconds in (16, 300):
            reading = section12.inspect_trial(self.capture(seconds), seconds)
            self.assertEqual(reading["state"], "measured")
            self.assertEqual(reading["elapsed_s"], 1)
            self.assertEqual(reading["analysis"]["hits"]["missed_periods"], 0)
            self.assertAlmostEqual(reading["reference"]["updates"]["max_gap_s"], 1 / 48)
        verdict, text = section12.row({16: self.capture(), 300: self.capture(300)})
        self.assertEqual(verdict, judge.NOT_YET)
        for term in ("Pi 4 high/16", "Pi 4 high/300", "CM3", "musical timing"):
            self.assertIn(term, text)
        self.assertIn("unmeasured", section12.row({16: self.capture()})[1])

    def test_stale_or_failed_completion_is_not_a_timed_success(self):
        import section12

        for change in [
            dict(after=[6, 17]),
            dict(after=[7, 18]),
            dict(poll=7 * 16 + 6),
            dict(was_active=False),
            dict(candidates=None),
            dict(prior_candidates=True),
            dict(began=107),
            dict(frames=100),
            dict(loaded_seconds=15),
            dict(restored=False),
            dict(tier="standard"),
            dict(model="Compute Module 3"),
            dict(console_complete=False),
        ]:
            with self.subTest(change=change):
                self.assertEqual(
                    section12.inspect_trial(dict(self.capture(), **change), 16)["state"], "incomplete"
                )
        self.assertEqual(
            section12.inspect_trial(dict(self.capture(), poll=(7 * 2 + 1) * 8 + 7), 16)["state"], "failed"
        )

    def test_each_clock_trace_must_cover_both_windows(self):
        import section12

        for change in [
            dict(hits=[]),
            dict(updates=[]),
            dict(marks=[10, 12, 11, 13]),
            dict(hits=[11, 10]),
            dict(updates=[[10, 0.4], [11, 0.4], [12, 0.4], [13, 0.4]]),
        ]:
            with self.subTest(change=change):
                self.assertEqual(
                    section12.inspect_trial(dict(self.capture(), **change), 16)["state"], "incomplete"
                )
        run = self.capture()
        run["hits"] = [v for v in run["hits"] if not 11 < v < 11.3]
        self.assertGreater(section12.inspect_trial(run, 16)["analysis"]["hits"]["missed_periods"], 4)

    def test_short_pass_uses_the_clock_events_on_each_side_of_its_boundaries(self):
        import section12

        trial = self.capture()
        trial.update(marks=[10.502, 10.508, 11.502, 11.508], began=100.002, ended=100.008)
        trial["began"], trial["ended"] = 105.002, 105.008
        trial["sent"] = [t + 94.5 for t in trial["marks"]]
        self.assertEqual(section12.inspect_trial(trial, 16)["state"], "measured")
        trial.pop("reference_xruns")
        self.assertEqual(section12.inspect_trial(trial, 16)["state"], "incomplete")

    def test_console_coverage_requires_both_markers_in_order_on_both_streams(self):
        import section12

        with tempfile.TemporaryDirectory() as directory:
            paths = [os.path.join(directory, name) for name in ("matron", "sclang")]
            for path in paths:
                with open(path, "w") as f:
                    f.write("1000.001 onset-console-start\n1002.001 onset-console-end\n")
            self.assertTrue(section12.console_present(paths))
            with open(paths[1], "w") as f:
                f.write("1000.001 onset-console-start\n1000.1 rig-console: lost pi:5556\n"
                        "1001.0 rig-console: listening to pi:5556\n1001.1 grey count error\n1002.0 onset-console-end\n")
            complete, faults = section12.read_consoles(paths)
            self.assertFalse(complete)
            self.assertEqual(faults, [["sclang", "grey count", "grey count error"]])
            with open(paths[1], "w") as f:
                f.write("1000.001 onset-console-end\n1002.001 onset-console-start\n")
            self.assertFalse(section12.console_present(paths))

    def test_1546_a_thinned_reference_cannot_redefine_the_period_or_hide_an_analysis_loss(self):
        import section12

        run = self.capture()
        run["updates"].pop(47)  # one missing arrival inside the analysis
        ref_start, ref_end = run["marks"][2:]
        run["updates"] = [
            row
            for i, row in enumerate(run["updates"])
            if not (ref_start - 0.035 < row[0] < ref_end + 0.035 and i % 2)
        ]
        result = section12.inspect_trial(run, 16)
        self.assertEqual(result["state"], "measured")
        self.assertAlmostEqual(result["update_period_s"], 1 / 48)
        self.assertEqual(result["analysis"]["updates"]["missed_periods"], 1)
        self.assertGreater(result["reference"]["updates"]["missed_periods"], 20)

    def test_1546_a_uniformly_thinned_calibration_cannot_attest_to_itself(self):
        import section12

        run = self.capture()
        run["updates"] = run["updates"][::2]
        result = section12.inspect_trial(run, 16)
        self.assertEqual(result["state"], "incomplete")
        self.assertEqual(result["elapsed_s"], 1)
        self.assertIsNone(result["analysis"]["updates"]["missed_periods"])

    def test_restoration_waits_for_empty_engine_slot_fresh_clear_and_sidecar_publication(self):
        from unittest.mock import Mock, patch
        import section12

        rig = Mock()
        # -1 means the slot has audio or a sidecar is still being published.
        rig.device.sc_value.side_effect = ["6", "-1", "7"]
        with patch.object(section12.time, "sleep"):
            self.assertEqual(section12.wait_empty(rig, 8, minimum_generation=7), 7)
        self.assertEqual(rig.device.sc_value.call_count, 3)
        query = rig.device.sc_value.call_args.args[0]
        for field in ("bufferFrames", "pathRenames", "peaksPath", "onsetsPath", "slotChanges"):
            self.assertIn(field, query)

    @unittest.skipUnless(shutil.which("sclang"), "requires local sclang")
    def test_onset_capture_removes_interrupted_observers_before_retry(self):
        from pathlib import Path
        import subprocess
        import rig as rig_module
        import section12

        paths = ["/rig/onset/" + edge for edge in section12.EDGE_NAMES]
        paths.extend(["/command/retrigger", "/command/setMasterDrift"])
        # Main dispatches received OSC packets through this method. Invoke it
        # synchronously so all installed handlers have run before reading.
        events = "; ".join(
            f"thisProcess.recvOSCmessage(Main.elapsedTime, NetAddr.localAddr, NetAddr.langPort, ['{path}', 0])"
            for path in paths
        )
        on, off = section12.RECEIPTS_ON, section12.RECEIPTS_OFF
        preflight = rig_module.SC_LEFTOVERS_OFF
        # A stale callback would write the next list even after its handle was lost.
        silence = "; ".join(['"rig-check-cleared".postln',
                             '(~rigOnsetFn.isNil and: { ~rigOnsetReceipts.isNil }).postln',
                             '~rigOnsetReceipts=List.new(32)', events, '~rigOnsetReceipts.size.postln',
                             '~rigOnsetReceipts=nil'])
        steps = []
        for scenario, commands in (
            ("ordinary", [on]), ("interrupted", [on, preflight, silence, on]),
            ("second-retry", [on, preflight, preflight, silence, on]), ("reinstall", [on, on]),
        ):
            steps.extend([f'"rig-case-{scenario}".postln', *commands, events,
                          section12.RECEIPTS_READ, off, silence])
        with tempfile.TemporaryDirectory() as folder:
            script = Path(folder, "onset-retry.scd")
            script.write_text("(\n" + ";\n".join(steps) + "; 0.exit;\n)\n")
            run = subprocess.run(["sclang", "-D", "-u", "0", str(script)], text=True,
                                 env=dict(os.environ, QT_QPA_PLATFORM="offscreen", QTWEBENGINE_DISABLE_SANDBOX="1"),
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=25)
        self.assertEqual(run.returncode, 0, run.stdout)
        outputs = run.stdout.split("rig-case-")[1:]
        self.assertEqual(len(outputs), 4, run.stdout)
        for output in outputs:
            with self.subTest(case=output.splitlines()[0]):
                receipts, _ = section12.read_receipts(output)
                self.assertEqual([r[0] for r in receipts], [*section12.EDGE_NAMES, "hit", "update"])
                for cleared in output.split("rig-check-cleared\n")[1:]:
                    self.assertEqual(cleared.splitlines()[:2], ["true", "0"])

    def test_unacknowledged_observer_is_stopped(self):
        import section12
        from unittest.mock import Mock

        device = Mock()
        device.sc.side_effect = ["REPL timed out", "observer off"]
        with self.assertRaises(norns.RigError):
            with section12.observer(device, "start", "observer on", "stop", "observer off"):
                self.fail("unconfirmed observer allowed a trial")
        self.assertEqual([c.args[0] for c in device.sc.call_args_list], ["start", "stop"])

    def test_pending_transients_keep_the_observed_graph_on_its_duration(self):
        import rejudge
        import section12
        from rig import Rig
        with tempfile.TemporaryDirectory() as folder:
            r = Rig("offline.invalid", folder)
            run = {"commit": "aaa", "date": "2026-12-03 12:00"}
            trial = {"started_ns": 100, "commit": "aaa"}
            r.save_json("12", "transients-16", trial, run=run)
            r.note_probe(startup.parse_probe("rig-probe t1 engine=1 voices=7 missing= nodes=master", "t1"),
                         "probe/master.txt")
            graph = list(r.engine_broken)
            section12.judgment(r)
            replay = Rig("offline.invalid", folder)
            for seconds in (None, 300, 16):
                if seconds:
                    r.save_json("12", "transients-%d" % seconds, dict(trial, started_ns=seconds), run=run)
                for _ in range(2):
                    rejudge.rejudge(replay, only=["12.3"])
                    row = r.read_json("verdicts.json", {})["12.3"]
                    self.assertEqual(row["verdict"], judge.NOT_YET)
                    self.assertEqual(row.get("engine_broken"), None if seconds == 16 else graph)

    def test_a_live_transient_trial_replaces_a_hand_override_only_when_12_3_rests_on_it(self):
        # review of #1800: a live trial whose file 12.3 is not judged on (unreadable, so the verdict comes
        # from the other duration's saved trial) is a rejudge of 12.3, which keeps a hand override
        import section12
        from rig import Rig
        with tempfile.TemporaryDirectory() as folder:
            r = Rig("offline.invalid", folder)
            run = {"commit": "aaa", "date": "2026-12-03 12:00"}
            r.save_json("12", "transients-300", {"started_ns": 300, "commit": "aaa"}, run=run)
            r.verdict("12.3", judge.FAILED, "heard at the device", "12/transients-300.json", override="by ear")
            typed = r.read_json("verdicts.json", {})["12.3"]
            r.save_json("12", "transients-16", {"commit": "aaa", "error": "the trial stopped"}, run=run)
            section12.judgment(r, live_source="12/transients-16.json")
            self.assertEqual(r.read_json("verdicts.json", {})["12.3"], typed)
            r.save_json("12", "transients-16", {"started_ns": 400, "commit": "aaa"}, run=run)
            section12.judgment(r, live_source="12/transients-16.json")
            self.assertNotIn("override", r.read_json("verdicts.json", {})["12.3"])

    def test_transient_xruns_survive_an_omitted_console_and_an_unrelated_probe(self):
        import rejudge
        import section12
        from rig import Rig
        with tempfile.TemporaryDirectory() as folder:
            r = Rig("offline.invalid", folder)
            run = {"commit": "aaa", "date": "2026-12-03 12:00"}
            trial = dict(self.capture(), started_ns=100, commit="aaa", xruns=3)
            r.save_json("12", "transients-16", trial, run=run)
            r.note_probe(startup.parse_probe("rig-probe t1 engine=1 voices=7 missing= nodes=master", "t1"),
                         "probe/master.txt")
            section12.judgment(r)
            r.save_json("12", "transients-16", trial, run=run)
            rejudge.rejudge(r, only=["12.3"])
            row = r.read_json("verdicts.json", {})["12.3"]
            self.assertEqual(row["verdict"], judge.FAILED)
            self.assertIn("analysis xruns 3", row["what"])
            self.assertNotIn("engine_broken", row)

    def test_partial_transient_evidence_can_be_rejudged_after_repair(self):
        import rejudge
        import section12
        from rig import Rig
        with tempfile.TemporaryDirectory() as folder:
            r = Rig("offline.invalid", folder)
            file = "12/transients-16.json"
            r.save_json("12", "transients-16", {})
            rejudge.rejudge(r, only=["12.3"])
            self.assertEqual(r.read_json("verdicts.json", {})["12.3"]["evidence"], file)
            # Also recover a pending row written before partial files were cited.
            r.verdict("12.3", *section12.row({}), evidence="")
            r.save_json("12", "transients-16", {"started_ns": 1234, "commit": "aaaa"},
                        run={"commit": "aaaa", "date": "2026-12-03 10:00"})
            self.assertIn("12.3", rejudge.rejudge(r, only=["12.3"]))
            self.assertEqual(r.read_json("verdicts.json", {})["12.3"]["evidence"], file)
            r.verdict("12.3", *section12.row({}), evidence="", override="operator refusal")
            self.assertNotIn("12.3", rejudge.rejudge(r, only=["12.3"]))
            r.verdict("12.3", judge.NOT_YET, "refused", evidence="other-note.txt")
            self.assertNotIn("12.3", rejudge.rejudge(r, only=["12.3"]))

    def test_rejudge_uses_only_the_latest_commits_own_durations(self):
        import section12
        from unittest.mock import Mock

        with tempfile.TemporaryDirectory() as folder:
            rig = Mock(out=folder)
            records, runs = {}, {}
            for seconds, began, commit in ((16, 10, "old"), (300, 20, "new")):
                name = "12/transients-%d.json" % seconds
                run = dict(self.receipt_capture(seconds) if commit == "new" else self.capture(seconds),
                           commit=commit, started_ns=began)
                run["consoles"] = []
                for kind in ("matron", "sclang"):
                    path = "12/transients-%d-%d/%s-123456.txt" % (seconds, began, kind)
                    os.makedirs(os.path.join(folder, os.path.dirname(path)), exist_ok=True)
                    with open(os.path.join(folder, path), "w") as f:
                        f.write("onset-console-start\nonset-console-end\n")
                    runs[path] = {"commit": commit}
                    run["consoles"].append(path)
                runs[name] = {"commit": commit}
                records[name] = run
            records["runs.json"] = runs
            rig.read_json.side_effect = lambda key, default: records.get(key, default)

            def judge_now():
                section12.judgment(rig)
                return rig.verdict.call_args.args[2]

            self.assertIn("high/16 unmeasured", judge_now())
            self.assertIn("high/300 1.0000 s", judge_now())
            name = "12/transients-300.json"
            runs[name]["commit"] = "different"
            text = judge_now()
            self.assertNotIn("high/300 1.0000 s", text)
            self.assertIn("commit", text)
            self.assertNotIn("high/16 1.0000 s", text)
            self.assertIn(name, rig.verdict.call_args.kwargs["evidence"])
            runs[name]["commit"] = "new"
            path = os.path.join(folder, records[name]["consoles"][1])
            with open(path, "w") as f:
                f.write("onset-console-start\ngrey count error\nonset-console-end\n")
            self.assertIn("grey count error", judge_now())
            os.remove(path)
            self.assertIn("console", judge_now())
            self.assertNotIn("analysis hits gap", judge_now())

    def test_musical_windows_must_cover_the_measured_editor_pass_and_match_reference_duration(self):
        import section12

        for changes in ({"ended": 135}, {"marks": [6, 7, 7.25, 8.25]}, {"sent": [105, 106, 106.25, 106.5]}):
            with self.subTest(changes=changes):
                run = dict(self.capture(), **changes)
                self.assertNotEqual(section12.inspect_trial(run, 16)["state"], "measured")

    def test_wide_clock_bridge_cannot_credit_a_late_marker_on_a_short_pass(self):
        import section12

        base = dict(
            self.capture(),
            began=105,
            ended=105.1,
            sent=[105, 105.1, 105.2, 105.3],
            bridges=[[104.38, 10, 104.62], [107.88, 13.5, 108.12]],
        )
        for marks in ([10.599, 10.600, 10.7, 10.8], [10.5, 10.6, 10.799, 10.8], [10.55, 10.65, 10.75, 10.85]):
            with self.subTest(marks=marks):
                trial = dict(base, marks=marks, reference_xruns=2)
                result = section12.inspect_trial(trial, 16)
                self.assertEqual(result["state"], "incomplete")
                self.assertAlmostEqual(result["elapsed_s"], 0.1)
                verdict, text = section12.row({16: trial})
                self.assertEqual(verdict, judge.NOT_YET)
                for term in ("editor elapsed 0.1000 s", "analysis xruns 0", "reference xruns 2"):
                    self.assertIn(term, text)
                self.assertNotIn("missed periods", text)
                self.assertEqual(section12.row({16: dict(trial, xruns=1)})[0], judge.FAILED)

    def test_truncated_subtick_span_cannot_borrow_an_adjacent_full_period(self):
        import section12

        # Both versions lie between the same two updates. Even the same
        # flanking events cannot turn a 0.1 ms stamp pair into 6 ms of coverage.
        trial = dict(
            self.capture(),
            began=105.002,
            ended=105.008,
            sent=[105.002, 105.008, 106.002, 106.008],
            marks=[10.5079, 10.508, 11.502, 11.508],
            bridges=[[104.493, 10, 104.501], [107.993, 13.5, 108.001]],
        )
        self.assertEqual(section12.inspect_trial(trial, 16)["state"], "incomplete")

    def test_proved_elapsed_time_is_reported_alongside_device_failure(self):
        import section12

        verdict, text = section12.row({16: dict(self.capture(), xruns=1)})
        self.assertEqual(verdict, judge.FAILED)
        for found in ("1.0000 s", "analysis xruns 1", "reference updates gap"):
            self.assertIn(found, text)
        broken = dict(self.capture(), poll=127, xruns=1)
        self.assertNotIn("1.0000 s", section12.row({16: broken})[1])

    def test_matron_is_stopped_even_when_the_engine_read_fails(self):
        import section12
        from unittest.mock import Mock, patch

        rig = Mock()
        with (
            patch.object(section12, "engine_state", side_effect=OSError("sclang unavailable")),
            patch.object(section12, "script", return_value="cleared") as script,
            patch.object(norns, "put_back_files") as files,
        ):
            with self.assertRaises(OSError):
                section12.restore_fixture(rig, 3, {})
            self.assertIn(section12.PUT_BACK, [call.args[1] for call in script.call_args_list])
            files.assert_not_called()

    def test_lost_keep_ack_only_releases_its_own_token(self):
        import section12
        from unittest.mock import Mock

        rig = Mock()
        for response in ("released", "absent", "foreign"):
            rig.device.lua.return_value = "rig-onset-token " + response
            self.assertEqual(section12.release_token(rig, "/fixture/a.wav"), response)
            code = rig.device.lua.call_args.args[0]
            self.assertIn('rig_onset.path=="/fixture/a.wav"', code)

    def test_measured_report_includes_reference_xruns_and_estimates(self):
        import section12

        _, reading = section12.row({16: dict(self.capture(), reference_xruns=2)})
        for term in ("reference xruns 2", "analysis xruns 0", "estimated missed periods"):
            self.assertIn(term, reading)

    def test_xrun_and_grey_count_are_device_failures(self):
        import section12

        for change in [dict(xruns=1), dict(console_faults=[["sclang", "grey count", "grey count error"]])]:
            self.assertEqual(section12.row({16: dict(self.capture(), **change)})[0], judge.FAILED)


class Section16(unittest.TestCase):
    """Section 16's measures (wavmeasure) and verdicts (section16.py)."""

    def test_a_steady_hold_trends_flat_and_a_fade_or_a_dulling_does_not(self):
        steady = [a + b for a, b in zip(sine(300, 8.0, amp=0.2), sine(3000, 8.0, amp=0.05))]
        flat = wm.hold_trend(steady, RATE, window_s=1.0)
        self.assertEqual(flat["windows"], 8)
        self.assertLess(abs(flat["level_per_min"]), 0.5)
        self.assertLess(abs(flat["tilt_per_min"]), 0.5)
        fading = [x * (1 - n / (16 * RATE)) for n, x in enumerate(steady)]
        self.assertLess(wm.hold_trend(fading, RATE, window_s=1.0)["level_per_min"], -10)
        dulling = [a + b * (1 - n / (10 * RATE)) for n, (a, b) in enumerate(zip(sine(300, 8.0, amp=0.2),
                                                                                  sine(3000, 8.0, amp=0.05)))]
        self.assertLess(wm.hold_trend(dulling, RATE, window_s=1.0)["tilt_per_min"], -20)

    def test_the_release_is_found_where_a_held_level_starts_its_last_fall(self):
        signal = decaying(8.0, 5.0, 2.0)
        self.assertAlmostEqual(wm.fall_start(signal, RATE), 5.0, delta=0.15)  # where it is 3 dB down
        self.assertIsNone(wm.fall_start(sine(300, 4.0, amp=0.2), RATE))

    def test_silent_padding_preserves_a_measured_fall_and_later_rebound(self):
        signal = decaying(3, 2, 0.45)
        # A short resurgence well below the held level but above the -40 dB crossing.
        signal.extend(sine(300, 0.1, amp=0.015))
        signal.extend([0.0] * (RATE // 5))
        start = wm.fall_start(signal, RATE)
        self.assertIsNotNone(start)
        padded = signal + [0.0] * (6 * RATE)
        self.assertEqual(wm.fall_start(padded, RATE), start)
        original, longer = (wm.tail(samples, RATE, start) for samples in (signal, padded))
        self.assertEqual(longer["seconds_to_minus_40_db"], original["seconds_to_minus_40_db"])
        self.assertEqual(longer["after_crossing"]["peak_db"], original["after_crossing"]["peak_db"])
        self.assertGreater(longer["after_crossing"]["peak_db"], -37)
        self.assertAlmostEqual(longer["after_crossing"]["seconds"] - original["after_crossing"]["seconds"], 6)
        self.assertIsNone(wm.fall_start([0.0] * (8 * RATE), RATE))

    def test_a_short_rebound_after_a_long_quiet_gap_remains_measured_when_padded(self):
        signal = decaying(3, 2, 60 / 55, freq=400)
        signal += [0.0] * (5 * RATE)
        signal += sine(400, .03, amp=.2 * 10 ** (-16 / 20))
        start = wm.fall_start(signal, RATE)
        self.assertIsNotNone(start)
        for padding in (.02, 8):
            padded = signal + [0.0] * int(padding * RATE)
            self.assertEqual(wm.fall_start(padded, RATE), start)
            self.assertGreater(wm.tail(padded, RATE, start)["after_crossing"]["peak_db"], -17)

    def test_a_band_rise_is_found_where_a_tone_enters(self):
        base = sine(220, 6.0, amp=0.2)
        entering = sine(990, 6.0, amp=0.1)
        signal = [a + (b if n >= 3 * RATE else 0.0) for n, (a, b) in enumerate(zip(base, entering))]
        self.assertAlmostEqual(wm.band_rise(signal, RATE, (970, 1010)), 3.0, delta=0.11)
        self.assertIsNone(wm.band_rise(base, RATE, (970, 1010)))

    def test_span_figures_tell_a_brighter_span_and_a_band_change(self):
        low, high = sine(300, 4.0, amp=0.2), sine(3000, 4.0, amp=0.05)
        signal = [a + (b if n >= 2 * RATE else 0.0) for n, (a, b) in enumerate(zip(low, high))]
        first, second = wm.span_figures(signal, RATE, 0.0, 2.0), wm.span_figures(signal, RATE, 2.0, 4.0)
        self.assertGreater(second["tilt_db"] - first["tilt_db"], 20)
        self.assertGreater(wm.band_change_db(first, second), 20)
        self.assertLess(wm.band_change_db(first, first), 0.01)
        louder = wm.span_figures([2 * x for x in signal], RATE, 0.0, 2.0)
        self.assertLess(wm.band_change_db(first, louder), 0.01)
        self.assertAlmostEqual(wm.band_change_db(first, louder, keep_level=True), 6.02, delta=0.05)

    def test_back_to_live_is_the_first_window_from_which_all_stay_close(self):
        self.assertEqual(section16.back_seconds([9.0, 8.0, 2.0, 7.0, 3.0, 2.0, 1.0], 0.5, 6.0), 2.0)
        self.assertIsNone(section16.back_seconds([9.0, 8.0, 2.0, 7.0], 0.5, 6.0))
        self.assertIsNone(section16.back_seconds([], 0.5, 6.0))

    def live(self, shimmer=0, side=0, capture=None):
        base = {"clock_pair_s": [1, 2], "clock_error_s": 0, "closing_pair_s": [23, 24], "b_s": 6.5, "release_s": 11.5, "entered_s": 11.5, "entry_window_s": 0.128,
                "back_s": 1.5, "live_spread_db": 1.0, "frozen_distance_db": 30.0,
                "b_scan": {"frozen_peak_rise_db": 0.3, "live_floor_rise_db": 34, "back_s": 1.5},
                "frozen_rise_db": 0.3, "live_rise_db": 35.0, "clicks": 0}

        base.update(channel=side, capture=capture or ("%032x" % (shimmer + 1)))
        base["b_scan"]["live_floor_dbfs"] = -35
        base.update(command_times_s={"opening": [1, 1], "closing": [23, 23], "b": [6.5, 6.5], "release": [11.5, 11.5]},
                    grid={"release_s": [11.5, 11.5], "placements": 1, "windows": 31, "b_placements": 1, "b_windows": 100, "spread_db": [1, 1], "back_s": [1, 1.5], "b_back_s": [1, 1.5]},
                    observed={"initial_frozen": 0, "a_playing": 1, "a_stopped": 1, "b_playing": 1, "hold": 1, "release": 0},
                    setup={"board": "Pi fixture", "host": "norns", "tier": "high", "size": .8, "damp": .5, "shimmer": shimmer, "requested_shimmer": shimmer, "voices": "true"},
                    kind="normal", flat_tops=0)
        sham = dict(base, kind="unchanged", entered_s=6.5, observed=dict(base["observed"], hold=0),
                    b_scan=dict(base["b_scan"], frozen_peak_rise_db=34, settled_floor_rise_db=30, settled_floor_dbfs=-38))
        late = dict(base, kind="delayed", entered_s=15.55, grid=dict(base["grid"], back_s=[4, 4.5], b_back_s=[4, 4.5]),
                    observed=dict(base["observed"], release=1, delayed=0),
                    command_times_s=dict(base["command_times_s"], delayed=[15.5,15.5]))
        return dict(base, controls={"unchanged": sham, "delayed": late})

    def hold_with_live(self, take):
        hold = self.hold()
        hold["shimmers"]["0"]["live"] = take
        return hold

    def test_a_varying_live_reference_without_matched_controls_is_unread(self):
        actual = self.live()
        actual.update(live_spread_db=6.4955, back_s=None, clock_error_s=.05917, controls={})
        for judge_case in (lambda a: judge.reverb_hold(self.hold_with_live(a)),
                           lambda a: judge.reverb_moves(self.moves(new_sound={"take": a}))):
            verdict, reason = judge_case(actual)
            self.assertEqual(verdict, judge.NOT_YET, reason)
            self.assertIn("control", reason)
            actual["frozen_rise_db"] = 9
            self.assertEqual(judge_case(actual)[0], judge.FAILED)
            actual["frozen_rise_db"] = .3

    def test_live_windows_stay_on_the_command_when_the_new_sound_is_early_or_late(self):
        rate = 16000
        for enters, expected in ((7, judge.FAILED), (18, judge.FAILED), (12, judge.PASSED)):
            signal = [0.2 * math.sin(2 * math.pi * (220 if n < enters * rate else 990) * n / rate)
                      for n in range(26 * rate)]
            live = section16.live_figures(signal, rate, self.live())
            hold = self.hold()
            hold["shimmers"]["0"]["live"] = live
            self.assertEqual(judge.reverb_hold(hold)[0], expected, live)
            self.assertEqual(self.moves_after_stop(self.moves(new_sound={"take": live}))[0], expected, live)
        old = self.hold()
        del old["shimmers"]["0"]["live"]["clock_pair_s"]
        self.assertEqual(judge.reverb_hold(old)[0], judge.NOT_YET)
        old = self.moves()
        del old["new_sound"]["take"]
        self.assertEqual(self.moves_after_stop(old)[0], judge.NOT_YET)

    def test_partial_live_clock_keeps_command_receipts_and_each_channels_clicks(self):
        rig = self.LiveRig(missing_left=True)
        with rig.patches():
            left, right = section16.released_live(rig, "fixture", "delayed")
        for row, count in ((left, 3), (right, 4)):
            self.assertIn("detected_clicks_s", row)
            self.assertEqual(len(row["detected_clicks_s"]), count)
            self.assertEqual(set(row["command_times_s"]), {"opening", "b", "release", "delayed", "closing"})
            self.assertEqual(row["observed"]["delayed"], 0)
        self.assertNotIn("grid", left)
        self.assertIn("grid", right)
        self.assertIsNone(left["detected_pairs_s"]["closing"])
        self.assertIsNotNone(right["detected_pairs_s"]["closing"])
        self.assertEqual(rig.voices, set())

    def test_live_endpoint_keeps_a_partially_observed_command_and_resets_the_arm(self):
        rig = self.LiveRig(abort=True)
        original = rig.finish
        def finish(*args):
            self.assertFalse(rig.voices, "arm must stop before blocking on WAV transfer")
            return original(*args)
        rig.finish = finish
        with rig.patches():
            rows = section16.released_live(rig, "fixture")
        for row in rows:
            self.assertIn("release read lost", row["read_error"])
            self.assertEqual(row["observed"]["before_release"], 1)
            self.assertIsNone(row["observed"]["release"])
            self.assertIn("release", row["command_times_s"])
            self.assertIn("b", row["command_times_s"])
        self.assertFalse(rig.frozen)
        self.assertFalse(rig.voices)

    def test_running_server_saw_disqualifies_b_even_if_the_engine_handle_was_removed(self):
        rig = self.LiveRig()
        sc = rig.sc
        def stray(code, wait, until):
            reply = sc(code, wait, until)
            if until.startswith("rig16-tree-"):
                return reply.rstrip("\n").replace("1001 1 ", "1001 2 ") + " 1201 -1 strataSaw\n"
            return reply
        rig.sc = stray
        with rig.patches():
            row = section16.released_live(rig, "fixture")[0]
        self.assertEqual(row["observed"]["before_b"], 1)
        self.assertNotIn("b_scan", row)

    def test_live_endpoint_wide_commands_keep_the_wave_unplaced(self):
        for event in ("b", "release", "delayed"):
            rig = self.LiveRig(wide=event)
            with rig.patches():
                row = section16.released_live(rig, "fixture", "delayed")[0]
            lo, hi = row["command_times_s"][event]
            self.assertGreater(hi - lo, .2)
            self.assertIsNotNone(row["closing_pair_s"])
            self.assertNotIn("b_scan", row)

    def test_release_controls_need_matching_setup_active_sham_and_late_readback(self):
        import copy
        for kind, key, value in (("unchanged", "setup", dict(self.live()["setup"], shimmer=1)),
                                 ("unchanged", "observed", dict(self.live()["controls"]["unchanged"]["observed"], initial_frozen=1)),
                                 ("unchanged", "flat_tops", 1), ("unchanged", "entered_s", None),
                                 ("unchanged", "b_scan", {"live_floor_rise_db": 40, "frozen_peak_rise_db": .3}),
                                 ("delayed", "observed", {"release": 1}), ("delayed", "grid", self.live()["grid"]),
                                 ("delayed", "clock_pair_s", [1.4, 2.4])):
            live = copy.deepcopy(self.live())
            live["controls"][kind][key] = value
            self.assertEqual(judge.reverb_moves(self.moves(new_sound={"take": live}))[0], judge.NOT_YET, (kind,key))
            live["frozen_rise_db"] = 12
            self.assertEqual(judge.reverb_moves(self.moves(new_sound={"take": live}))[0], judge.FAILED)

    def test_each_return_triplet_must_match_the_enclosing_shimmer(self):
        import copy
        for expected in (0, 1):
            actual = copy.deepcopy(self.live(expected))
            for row in (actual, *actual["controls"].values()):
                row["setup"].update(requested_shimmer=1 - expected, shimmer=1 - expected)
            if expected == 0:
                verdict = lambda: judge.reverb_moves(self.moves(new_sound={"take": actual}))
            else:
                hold = self.hold()
                hold["shimmers"]["1"]["live"] = actual
                verdict = lambda: judge.reverb_hold(hold)
            self.assertEqual(verdict()[0], judge.NOT_YET)
            actual["frozen_rise_db"] = 9
            self.assertEqual(verdict()[0], judge.FAILED)

    def test_an_unchanged_b_band_can_cross_its_relative_deadline_without_losing_b(self):
        import copy
        live = copy.deepcopy(self.live())
        for row in (live, live["controls"]["unchanged"]):
            row["b_scan"]["back_s"] = 3.9604
            row["grid"]["b_back_s"] = [3.85, 3.961]
        verdict, reason = judge.reverb_moves(self.moves(new_sound={"take": live}))
        self.assertEqual(verdict, judge.NOT_YET, reason)
        live["b_scan"]["after_deadline_missing"] = {"start_s": 15.4, "end_s": 15.48, "rise_db": 0.5}
        verdict, reason = judge.reverb_moves(self.moves(new_sound={"take": live}))
        self.assertEqual(verdict, judge.FAILED, reason)

    def test_grid_includes_a_reference_possible_only_inside_the_clock_bracket(self):
        from unittest.mock import patch
        rate = 8192
        def spectrum(samples, rate, start, end):
            return {"bands_db": [{16.5: -6.1, 19.: 4.}.get(start, 0)]}
        with patch.object(section16, "figures", spectrum):
            def grid(lo, hi):
                return live_return.clock_grid(range(21 * rate), rate, [lo, hi])
            for point in (11.45, 11.55):
                self.assertLess(grid(point, point)["spread_db"][1], 6)
            interval = grid(11.45, 11.55)
            self.assertGreater(interval["spread_db"][1], 6)
            self.assertLess(interval["spread_db"][0], 6)

    class LiveRig:
        """Loopback REPLs hear the commands. Two long network legs surround each endpoint observation."""
        class Clock:
            def __init__(self): self.now = 0.
            def monotonic(self): return self.now
            def monotonic_ns(self): return int(self.now * 1e9)
            def sleep(self, seconds): self.now += seconds
            time = monotonic

        def __init__(self, missing_left=False, abort=False, wide=None, leaked=False, extra=(0, 0)):
            self.clock, self.device, self.frozen, self.voices = self.Clock(), self, 0, set()
            self.action, self.reads = None, 0
            self.missing_left, self.abort, self.wide, self.leaked, self.extra = missing_left, abort, wide, leaked, extra

        def record_start(self, seconds, name, *, isolate_signals=False):
            self.start = self.clock.now
            self.commands, self.marks = [], []
            return {"name": name, "seconds": seconds}

        def report(self, code, *_):
            if "toggle_voice" in code:
                self.voices.add(int(re.search(r"toggle_voice\((\d+)", code)[1]))
            if "rig.stop_all" in code:
                self.voices.clear()
            if "reverb_freeze" in code:
                self.frozen = int(re.search(r'reverb_freeze", (\d)', code)[1])
            self.commands.append((self.clock.now - self.start, 7 in self.voices and (not self.frozen or self.leaked)))

        def lua(self, code, wait, until):
            self.report(code)
            return until

        def sc(self, code, wait, until):
            if until.startswith("rig16-tree-"):
                self.reads += 1
                return until + "1001 /g_queryTree.reply 0 1001 1 1200 -1 strataReverbFDN\n"
            if until.startswith("rig-stage-"):
                self.reads += 1
                if self.action and self.reads == 2 and self.action == self.wide:
                    self.clock.sleep(.25)
                if self.action == "release" and self.reads == 2 and self.abort:
                    raise norns.RigError("release read lost")
                if "voiceKey(6)" in code and r"control=\gate" in code:
                    value = int(7 in self.voices)
                elif r"control=\frozen" in code:
                    value = self.frozen
                else:
                    value = int((1 in self.voices) != (".not.binaryValue" in code))
                return until + str(value)
            if "sendMsg('/s_new'" in code:
                t = self.clock.now - self.start
                self.marks += [(t, .5), (t + 1, .5)]
                self.clock.sleep(1.02)
            return until

        def ssh(self, command, **kw):
            import reverb_clock
            self.action, before, after = command.split()[-3:]
            self.reads = 0
            self.clock.sleep(.16)
            result = reverb_clock.measure(self, self.action, int(before), int(after))
            self.clock.sleep(.16)
            self.action = None
            return json.dumps(result)

        def finish(self, _, seconds):
            rate = 8192
            start = next((t for t, heard in self.commands if heard), seconds)
            signal = [.2 * math.sin(2 * math.pi * (990 if n >= start * rate else 220) * n / rate)
                      for n in range(seconds * rate)]
            return rate, [signal, [x / 2 for x in signal]], {"channels": [
                {"clicks": [m for i, m in enumerate(self.marks) if not (self.missing_left and side == 0 and i == 2)]
                 + [(10 + i / 10, .1) for i in range(self.extra[side])]} for side in (0, 1)]}

        def patches(self, setup=None):
            from contextlib import ExitStack, nullcontext
            from unittest.mock import patch
            import reverb_clock
            stack = ExitStack()
            stack.enter_context(patch.object(section16, "time", self.clock))
            stack.enter_context(patch.object(reverb_clock, "time", self.clock))
            stack.enter_context(patch.object(section16, "live_setup", return_value=setup or {}))
            stack.enter_context(patch.object(section16, "live_wav", lambda rig, handle: nullcontext(self.finish(rig, handle["seconds"]))))
            return stack

    def test_live_collector_counts_extra_clicks_on_either_channel(self):
        for extra in ((0, 0), (1, 0), (0, 1), (4, 4)):
            rig = self.LiveRig(extra=extra)
            with rig.patches():
                live = section16.released_live(rig, "fixture")
            self.assertEqual([channel["clicks"] for channel in live], list(extra))

    def test_live_source_uses_a_fixed_harmonic_wave_and_checks_its_actual_parameters(self):
        from unittest.mock import Mock, patch
        rig = Mock(out="/tmp/offline", host="offline")
        rig.device.lua.side_effect = lambda code, **kw: kw["until"] + " 288"
        with patch.object(section16.section4, "voice_plain") as plain:
            section16.begin(rig)
        b = plain.call_args_list[0].kwargs
        self.assertEqual(b["type"], section16.section4.TYPE_WAVE)
        for key, expected in (("morph", .43), ("morphDepth", 0), ("detune", 0),
                              ("grain_spread", 0), ("pan_wander", 0)):
            self.assertEqual(b[key], expected)
        with patch.object(section16, "identify", return_value={}), patch.object(section16, "read_stage"):
            setup = section16.live_setup(rig, 0)
        self.assertEqual(setup["b_source"], "fixed-wave")
        check = rig.device.lua_value.call_args.args[0]
        for key in ("type", "morph", "morphDepth", "detune", "grain_spread", "pan_wander"):
            self.assertIn('params:get("v7_%s") - %g' % (key, b[key]), check)

    def test_broadband_reference_follows_the_delayed_opening_but_return_uses_nominal_release(self):
        # B's fundamental returns promptly after the actual opening. A second harmonic takes 2 s
        # to settle there, or 4 s on a defective normal arm. A varying reference stays unread.
        class HarmonicRig(self.LiveRig):
            def __init__(self, fault=None):
                super().__init__()
                self.fault = fault

            def record_start(self, seconds, name, *, isolate_signals=False):
                self.name = name.rsplit("-", 1)[0]
                return super().record_start(seconds, name, isolate_signals=isolate_signals)

            def finish(self, rig, seconds):
                rate, channels, summary = super().finish(rig, seconds)
                opened = next(t for t, heard in self.commands if heard)
                unchanged = self.name.endswith("-unchanged")
                delay = 4 if self.name == "fixture" and self.fault == "slow" else 2
                for side, samples in enumerate(channels):
                    for n in range(int((opened + delay) * rate), len(samples)):
                        t = n / rate
                        amp = .01 if unchanged and self.fault == "varying" and int(t * 2) % 2 else .1
                        samples[n] += amp / (side + 1) * math.sin(2 * math.pi * 1980 * t)
                return rate, channels, summary

        for fault, expected in ((None, judge.PASSED), ("slow", judge.FAILED), ("varying", judge.NOT_YET)):
            rig = HarmonicRig(fault)
            setup = dict(self.live()["setup"], b_source="fixed-wave")
            with rig.patches(setup):
                rows = section16.live_with_controls(rig, "fixture", 0, self.live()["capture"])
            left, right = json.loads(json.dumps(rows))
            moves = self.moves(new_sound={"take": left})
            moves["right_channel"]["new_sound"] = {"take": right}
            status, reason = self.moves_after_stop(moves)
            self.assertEqual(expected, status, reason)
            for row in (left, right):
                late = row["controls"]["delayed"]
                times = late["command_times_s"]
                delay = times["delayed"][1] - times["release"][0]
                self.assertEqual(late["grid"]["broadband_reference_s"], [delay + 5, delay + 8])
                self.assertGreater(live_return.instrument(late, "delayed")[0], 3)
                self.assertLess(late["release_s"] + delay + 8, late["closing_pair_s"][0] - .3)
                late["grid"]["broadband_reference_s"] = [5, 8]
                self.assertIsNone(live_return.instrument(late, "delayed"))
            if fault == "slow":
                self.assertIn("broadband not back", reason)
            elif fault == "varying":
                self.assertIn("broadband return unqualified", reason)

    def test_reference_probe_keeps_only_scoped_concurrent_dry_and_wet_observations(self):
        import reverb_clock
        from unittest.mock import Mock
        rig = Mock()
        # Four channel groups of five envelope readings on each server reply.
        levels = " ".join(str(i) for i in range(20))
        def reply(code, wait, until):
            token = until.removesuffix("-end")
            return "\n".join([token+"-other 1 "+levels, token+" 1 "+levels,
                              token+" 2 incomplete", token+" 2 "+levels])
        rig.device.sc.side_effect = reply
        result = reverb_clock.source_spectrum(rig)
        self.assertEqual(result["frames"], [[1]+list(range(20)), [2]+list(range(20))])
        self.assertIn("error", result)
        self.assertEqual(result["bands_hz"], [220, 990, 1980, 3960, 7920])
        self.assertLessEqual(*result["times"])
        code = rig.device.sc.call_args.args[0]
        for guard in ("reverbSendPost", "reverbReturn", "In.ar", "argTemplate:[id]",
                      "doneAction:2", "reader.free", "'/d_free'"):
            self.assertIn(guard, code)

    def test_fixed_wave_precondition_rejects_a_still_running_b_voice(self):
        tree = {"root": 1001, "reply": "/g_queryTree.reply 0 1001 2 1200 -1 strataReverbFDN 1201 -1 strataWave"}
        self.assertEqual(section16.live_voice_present(tree), 1)

    def test_matched_live_collector_drives_normal_unchanged_and_delayed_audio(self):
        rig = self.LiveRig()
        with rig.patches(self.live()["setup"]):
            takes = section16.live_with_controls(rig, "fixture", 0, self.live()["capture"])
        left, right = json.loads(json.dumps(takes))
        for side, channel in enumerate((left, right)):
            for kind, row in [("normal", channel), *channel["controls"].items()]:
                self.assertEqual((row["capture"], row["channel"]), (self.live()["capture"], side))
                self.assertIsNotNone(live_return.instrument(row, kind), row)
            self.assertGreater(channel["controls"]["delayed"]["grid"]["back_s"][0], judge.LIVE_BACK_S)
        for kind in ("unchanged", "delayed"):
            lscan, rscan = (c["controls"][kind]["b_scan"] for c in (left, right))
            self.assertAlmostEqual(lscan["live_floor_dbfs"] - rscan["live_floor_dbfs"], 6.02, places=2)
        moves = self.moves(new_sound={"take": left})
        moves["right_channel"]["new_sound"] = {"take": right}
        status, reason = self.moves_after_stop(moves)
        self.assertEqual(status, judge.PASSED, reason)

    def test_endpoint_clock_preserves_a_measured_leak_and_rejects_a_wrong_before_state(self):
        rig = self.LiveRig(leaked=True)
        with rig.patches(self.live()["setup"]):
            left, right = section16.live_with_controls(rig, "fixture", 0, self.live()["capture"])
        moves = self.moves(new_sound={"take": left})
        moves["right_channel"]["new_sound"] = {"take": right}
        status, reason = judge.reverb_moves(moves)
        self.assertEqual(status, judge.FAILED, reason)
        self.assertIn("before release", reason)
        take = self.live()
        take.update(clock_source="device-monotonic")
        self.assertIsNone(live_return.instrument(take, "normal"))

    @unittest.skipUnless(shutil.which("sclang"), "requires local sclang")
    def test_withheld_live_marker_and_control_replies_retire_their_osc_readers(self):
        import reverb_clock
        import socket
        import subprocess
        from pathlib import Path
        from unittest.mock import Mock
        rig = Mock()
        rig.device.sc.side_effect = norns.RigError("no device")
        code = []
        for key in ("b_gate", "frozen"):
            with self.assertRaises(norns.RigError):
                section16.read_stage(rig, key, 1)
            code.append(rig.device.sc.call_args.args[0])
        code.extend(expr % "fixture-ack" for expr in (reverb_clock.MARKER_DEF, reverb_clock.MARKER_PLAY))
        # Hold the UDP port open without answering. No scsynth or device is needed.
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sink, tempfile.TemporaryDirectory() as folder:
            sink.bind(("127.0.0.1", 0))
            requests = ";\n".join(c.replace("Crone.server", "~testServer").replace("Crone.engine", "~testEngine")
                                  for c in code)
            program = Path(folder, "withheld.scd")
            program.write_text(r"""(
                var n, baseline, count={OSCFunc.allFuncProxies.values.collect(_.size).sum};
                ~testServer=Server(\rig16Lost,NetAddr("127.0.0.1",%d));
                n=Synth.basicNew(\fixture,~testServer,12345);
                ~testEngine=(synths:(voice:n,reverb:n),voiceKey:{\voice});
                n.register; n.unregister;
                baseline=count.value;
                %s;
                SystemClock.sched(5,{ [\retained,count.value-baseline].postln; 0.exit; nil });
            )""" % (sink.getsockname()[1], requests))
            env = dict(os.environ, QT_QPA_PLATFORM="offscreen", QTWEBENGINE_DISABLE_SANDBOX="1")
            run = subprocess.run(["sclang", "-D", "-u", "0", str(program)], env=env, text=True,
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=20)
            self.assertEqual(run.returncode, 0, run.stdout)
            self.assertRegex(run.stdout, r"\[\s*retained,\s*0\s*\]")

    def test_live_endpoint_places_each_channel_from_its_own_detected_pair(self):
        rig = self.LiveRig()
        original = rig.finish
        def finish(*args):
            rate, channels, summary = original(*args)
            summary["channels"][1]["clicks"] = [(t + .004, v) for t, v in summary["channels"][1]["clicks"]]
            return rate, channels, summary
        rig.finish = finish
        with rig.patches():
            left, right = section16.released_live(rig, "fixture")
        self.assertAlmostEqual(right["release_s"] - left["release_s"], .004)

    def test_one_missing_closing_click_preserves_the_other_channels_measured_failure(self):
        for missing, leaked, expected in ((0, False, judge.NOT_YET), (0, True, judge.FAILED), (1, True, judge.FAILED)):
            rig = self.LiveRig(leaked=leaked)
            original = rig.finish
            def finish(*args):
                rate, channels, summary = original(*args)
                if rig.voices and len(rig.marks) == 4:
                    summary["channels"][missing]["clicks"].pop(2)
                return rate, channels, summary
            rig.finish = finish
            with rig.patches(self.live()["setup"]):
                left, right = section16.live_with_controls(rig, "fixture", 0, self.live()["capture"])
            moves = self.moves(new_sound={"take": left})
            moves["right_channel"]["new_sound"] = {"take": right}
            status, reason = judge.reverb_moves(moves)
            self.assertEqual(status, expected, reason)
            self.assertIn("b_scan", (left, right)[1-missing])
            self.assertNotIn("b_scan", (left, right)[missing])

    def test_endpoint_replay_checks_the_raw_brackets_before_scoring_a_reported_leak_or_click(self):
        for key, value in (("frozen_rise_db", 18), ("clicks", 1)):
            take = self.live()
            take[key] = value
            take.update(clock_source="device-monotonic", stereo_clock=True,
                        before_b_tree={"root": 1001, "reply": "/g_queryTree.reply 0 1001 1 1200 -1 strataReverbFDN"})
            take["observed"].update(opening=1, closing=1, before_b=0, before_release=1)
            self.assertEqual(judge.reverb_hold(self.hold_with_live(take))[0], judge.FAILED)
            take["command_times_s"]["release"] = [11.35, 11.65]
            self.assertEqual(judge.reverb_hold(self.hold_with_live(take))[0], judge.NOT_YET)

    def test_rejudge_requires_the_live_triplets_own_capture_and_channel(self):
        import rejudge
        import rig as rigmod
        for item, name, make in (("16.1", "reverb-hold", self.hold), ("16.2", "reverb-moves", self.moves)):
            def select(row):
                return row["shimmers"]["0"]["live"] if item == "16.1" else row["new_sound"]["take"]
            with tempfile.TemporaryDirectory() as folder:
                rig = rigmod.Rig("offline", folder, results_path=os.path.join(folder, "R.md"))
                def replay(out):
                    rig.save_json("16", name, out)
                    rejudge.rejudge(rig, only=[item])
                    return rig.read_json("verdicts.json", {})[item]["verdict"]
                for swapped in ("control channel", "whole channel", "control capture", "whole capture", "missing receipt"):
                    out = make()
                    actual, other = select(out), select(out["right_channel"])
                    if swapped == "control channel":
                        actual["controls"]["unchanged"] = copy.deepcopy(other["controls"]["unchanged"])
                    elif swapped == "whole channel":
                        actual.clear()
                        actual.update(copy.deepcopy(other))
                    elif swapped == "missing receipt":
                        actual["controls"]["delayed"].pop("capture", None)
                    else:
                        rows = ([actual, *actual["controls"].values()] if swapped == "whole capture"
                                else [actual["controls"]["delayed"]])
                        for reading in rows:
                            reading["capture"] = "f" * 32
                    self.assertEqual(replay(out), judge.NOT_YET, (item, swapped))
                    if swapped in ("control channel", "control capture", "missing receipt"):
                        actual["frozen_rise_db"] = 12
                        self.assertEqual(replay(out), judge.FAILED, (item, swapped))

    def test_stereo_reverb_uses_the_shared_console_window_on_both_outputs(self):
        self.stub_large_placement()
        import rejudge
        import rig as rigmod
        for item, name, make, measure in (("16.1", "reverb-hold", self.hold, judge.reverb_hold),
                                          ("16.2", "reverb-moves", self.moves, self.moves_after_stop)):
            with self.subTest(item=item), tempfile.TemporaryDirectory() as folder:
                rig = rigmod.Rig("offline", folder, results_path=os.path.join(folder, "R.md"))
                out = make()
                for condition, expected in (("covered", judge.PASSED), ("missing sclang", judge.NOT_YET),
                                            ("right clicks", judge.FAILED)):
                    if condition == "missing sclang":
                        out["console_coverage"][0].pop("sclang")
                    elif condition == "right clicks":
                        right = out["right_channel"]
                        case = right["shimmers"]["0"] if item == "16.1" else right["size"]
                        case["clicks"] = 3
                    self.assertEqual(measure(out)[0], expected, condition)
                    rig.save_json("16", name, out)
                    rejudge.rejudge(rig, only=[item])
                    self.assertEqual(rig.read_json("verdicts.json", {})[item]["verdict"], expected, condition)

    def test_unread_optional_controls_cannot_hide_measured_faults_on_rejudge(self):
        self.stub_large_placement()
        import rejudge
        import rig as rigmod
        for item, name, make in (("16.1", "reverb-hold", self.hold), ("16.2", "reverb-moves", self.moves)):
            with tempfile.TemporaryDirectory() as folder:
                rig = rigmod.Rig("offline", folder, results_path=os.path.join(folder, "R.md"))
                for key in ("controls", "delayed", "unchanged"):
                    for unread in (None, ["partial"], "unread"):
                        out = make()
                        rig.save_json("16", name, out)
                        rejudge.rejudge(rig, only=[item])
                        self.assertEqual(rig.read_json("verdicts.json", {})[item]["verdict"], judge.PASSED)
                        live = out["shimmers"]["0"]["live"] if item == "16.1" else out["new_sound"]["take"]
                        parent = live if key == "controls" else live["controls"]
                        parent[key] = unread
                        for rise, expected in ((0.3, judge.NOT_YET), (12, judge.FAILED)):
                            live["frozen_rise_db"] = rise
                            rig.save_json("16", name, out)
                            rejudge.rejudge(rig, only=[item])
                            self.assertEqual(rig.read_json("verdicts.json", {})[item]["verdict"], expected)

    def test_owned_reverb_setup_failure_saves_each_cleanup_error_before_reraising(self):
        from unittest.mock import patch
        import rig as rig_module

        with tempfile.TemporaryDirectory() as tmp:
            rig = rig_module.Rig("offline", tmp, results_path=os.path.join(tmp, "RESULTS.md"))
            source_error = KeyboardInterrupt("startup interrupted")
            with patch.object(rig, "listen"), patch.object(section16.time, "sleep"), \
                    patch.object(rig.device, "lua", side_effect=lambda code, **kw: kw["until"] + (" 288" if kw["until"].startswith("rig-kept") else " 0")) as lua, \
                    patch.object(rig, "report", side_effect=[source_error, OSError("stop lost")]), \
                    patch.object(rig, "quiet", side_effect=OSError("console lost")), \
                    self.assertRaises(KeyboardInterrupt) as caught:
                section16.reverb_hold(rig)
            self.assertIs(caught.exception, source_error)
            self.assertEqual(lua.call_count, 2)
            self.assertTrue(lua.call_args.kwargs["until"].startswith("rig-put-"))
            errors = rig.read_json("16/reverb-hold.json", {})["acquisition_errors"]
            self.assertIn("restore stop: stop lost", errors)
            self.assertIn("restore: no completed rig-put count for the saved parameters", errors)
            self.assertIn("consoles: console lost", errors)

    def test_only_the_emitted_restore_count_qualifies_the_reverb_case(self):
        self.stub_large_placement()
        from unittest.mock import patch
        import rejudge
        import rig as rigmod
        for item, name, make in (("16.1", "reverb-hold", self.hold), ("16.2", "reverb-moves", self.moves)):
            with tempfile.TemporaryDirectory() as folder:
                rig = rigmod.Rig("offline", folder, results_path=os.path.join(folder, "R.md"))
                for reply, expected in (("other log\n {marker} 288\r\n", judge.PASSED),
                                        ("echo", judge.NOT_YET), ("Lua: error applying params", judge.NOT_YET),
                                        ("{marker} 287", judge.NOT_YET), ("{marker} 288 extra", judge.NOT_YET),
                                        ("rig-put-stale 288", judge.NOT_YET)):
                    out = dict(make(), parameter_snapshot={"token": "a"*32, "count": 288})
                    def respond(code, **kwargs):
                        return code if reply == "echo" else reply.format(marker=kwargs["until"])
                    verdict = getattr(judge, name.replace("-", "_"))
                    with patch.object(rig, "report"), patch.object(rig.device, "lua", side_effect=respond), \
                            patch.object(rig, "quiet", return_value=([], [])), patch.object(section16.time, "sleep"):
                        section16.finish_reverb_case(rig, out, name, item, verdict, True)
                    rejudge.rejudge(rig, only=[item])
                    self.assertEqual(rig.read_json("verdicts.json", {})[item]["verdict"], expected, (reply, item))
                    if expected == judge.NOT_YET:
                        live = out["shimmers"]["0"]["live"] if item == "16.1" else out["new_sound"]["take"]
                        live["frozen_rise_db"] = 10
                        self.assertEqual(verdict(out)[0], judge.FAILED)

    def test_partial_live_acquisition_replaces_old_results_and_keeps_sibling_failures(self):
        self.stub_large_placement()
        from unittest.mock import Mock, patch
        import rejudge
        import reverb_twins
        import rig as rigmod

        for item, name, make in (("16.1", "reverb-hold", self.hold), ("16.2", "reverb-moves", self.moves)):
            for failed_arm in ("normal", "unchanged", "delayed"):
                def acquire(rig, name, kind, shimmer):
                    if kind == failed_arm:
                        raise norns.RigError("readback lost")
                    def row(i):
                        live = self.live(shimmer, i)
                        return dict(live, frozen_rise_db=12) if kind == "normal" else live["controls"][kind]
                    return [row(i) for i in (0, 1)]

                with tempfile.TemporaryDirectory() as folder:
                    rig = rigmod.Rig("offline", folder, results_path=os.path.join(folder, "R.md"))
                    rig.save_json("16", name, make())
                    rejudge.rejudge(rig, only=[item])
                    self.assertEqual(rig.read_json("verdicts.json", {})[item]["verdict"], judge.PASSED)
                    restore = Mock(side_effect=norns.RigError("restore unanswered"))
                    with patch.object(rig, "listen"), patch.object(rig, "report"), \
                            patch.object(rig, "quiet", return_value=([], [])), patch.object(section16.time, "sleep"), \
                            patch.object(reverb_twins, "capture", return_value={}), patch.multiple(
                                section16, begin=Mock(return_value={}), end=restore, sets=Mock(),
                                toggle_tail_take=Mock(), unfrozen_tail=Mock(return_value=[{}, {}]), click_proof=Mock(return_value=[]),
                                frozen_hold=Mock(return_value=[{}, {"hold": {"seconds": 60, "level_range_db": 28}}]),
                                small_reference_state=Mock(return_value={}), held_shown=Mock(return_value={}),
                                frozen_events=lambda r, n, k: {"clock": {}, "channels": [{}, {"cut": True}]},
                                released_live=acquire):
                        getattr(section16, name.replace("-", "_"))(rig)
                    restore.assert_called_once()
                    saved = rig.read_json("16/" + name + ".json", {})
                    live = saved["shimmers"]["0"]["live"] if item == "16.1" else saved["new_sound"]["take"]
                    arms = dict(live["controls"], normal=live)
                    self.assertEqual([k for k,v in arms.items() if v.get("read_error")], [failed_arm])
                    self.assertIn("restore unanswered", saved["acquisition_errors"][0])
                    for replay in (False, True):
                        if replay:
                            rejudge.rejudge(rig, only=[item])
                        verdict = rig.read_json("verdicts.json", {})[item]
                        self.assertEqual(verdict["verdict"], judge.FAILED, verdict)
                        self.assertIn("readback lost", verdict["what"])
                        if failed_arm != "normal":
                            self.assertIn("new sound was heard", verdict["what"])

    def test_reverb_finalizer_retains_evidence_and_the_first_cleanup_interrupt(self):
        from unittest.mock import Mock, patch
        import rejudge
        import rig as rigmod

        for name, item, make in (("reverb-hold", "16.1", self.hold), ("reverb-moves", "16.2", self.moves)):
            for fault in (False, True):
                for first in ("restore", "consoles"):
                    with self.subTest(item=item, fault=fault, first=first), tempfile.TemporaryDirectory() as folder:
                        rig = rigmod.Rig("offline", folder, results_path=os.path.join(folder, "R.md"))
                        out = make()
                        if fault:
                            normal = out["shimmers"]["0"]["live"] if item == "16.1" else out["new_sound"]["take"]
                            normal["frozen_rise_db"] = 18
                        expected = judge.FAILED if fault else judge.NOT_YET
                        original = KeyboardInterrupt(first + " interrupted")
                        restore = Mock(side_effect=original if first == "restore" else None)
                        quiet = Mock(side_effect=original if first == "consoles" else SystemExit("second interrupt"))
                        measure = getattr(judge, name.replace("-", "_"))
                        with patch.object(section16, "end", restore), patch.object(rig, "quiet", quiet), \
                                self.assertRaises(KeyboardInterrupt) as raised:
                            section16.finish_reverb_case(rig, out, name, item, measure, True)
                        self.assertIs(raised.exception, original)
                        restore.assert_called_once()
                        quiet.assert_called_once()
                        saved = rig.read_json("16/" + name + ".json", {})
                        self.assertIn(first + ": " + str(original), saved["acquisition_errors"])
                        if first == "restore":
                            self.assertIn("consoles: second interrupt", saved["acquisition_errors"])
                        for replay in (False, True):
                            if replay:
                                rejudge.rejudge(rig, only=[item])
                            self.assertEqual(rig.read_json("verdicts.json", {})[item]["verdict"], expected)

    def test_interrupt_stopping_reverb_still_attempts_saved_parameters(self):
        from unittest.mock import patch
        import rig as rigmod
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline", folder, results_path=os.path.join(folder, "R.md"))
            original = SystemExit(129)
            with patch.object(rig, "report", side_effect=original), patch.object(section16.time, "sleep"), \
                    patch.object(rig.device, "lua", side_effect=norns.RigError("parameter reply lost")) as put, \
                    patch.object(rig, "quiet", return_value=([], [])), self.assertRaises(SystemExit) as raised:
                section16.finish_reverb_case(rig, dict(self.hold(), parameter_snapshot={"token": "b"*32, "count": 288}), "reverb-hold", "16.1", judge.reverb_hold, True)
            self.assertIs(raised.exception, original)
            put.assert_called_once()
            self.assertTrue(put.call_args.kwargs["until"].startswith("rig-put-"))
            errors = rig.read_json("16/reverb-hold.json", {})["acquisition_errors"]
            self.assertIn("restore stop: 129", errors)
            self.assertIn("restore: parameter reply lost", errors)
            self.assertEqual(rig.read_json("verdicts.json", {})["16.1"]["verdict"], judge.NOT_YET)

    def test_interrupted_console_teardown_keeps_already_recorded_faults(self):
        from pathlib import Path
        from unittest.mock import Mock, patch
        import rejudge
        import rig as rigmod
        for during in ("stop", "recurrence"):
            with self.subTest(during=during), tempfile.TemporaryDirectory() as folder:
                rig = rigmod.Rig("offline", folder, results_path=os.path.join(folder, "R.md"))
                original = KeyboardInterrupt("console " + during + " interrupted")
                listeners = []
                for port, name, line in ((norns.LUA_PORT, "matron", "lib/strata.lua:123: attempt to index nil"),
                                         (norns.SC_PORT, "sclang", "ERROR: acoustic node failed")):
                    path = Path(folder) / (name + ".txt")
                    path.write_text("1.0 rig-console: listening to offline:%d\n1.2 %s\n"
                                    "1.3 not loaded: the scenes in no PSET could not be kept\n" % (port, line))
                    listeners.append(Mock(path=str(path), port=port))
                rig.listeners = listeners.copy()
                if during == "stop":
                    listeners[0].stop.side_effect = [original, None]
                else:
                    rig.recurrence = Mock(side_effect=original)
                out = self.hold()
                with patch.object(section16, "end"), self.assertRaises(KeyboardInterrupt) as raised:
                    section16.finish_reverb_case(rig, out, "reverb-hold", "16.1", judge.reverb_hold, True)
                self.assertIs(raised.exception, original)
                listeners[1].stop.assert_called_once()
                self.assertEqual(rig.listeners, [])
                saved = rig.read_json("16/reverb-hold.json", {})
                self.assertEqual([fault[1] for fault in saved["faults"]], ["lua error", "sclang error"])
                self.assertTrue(judge.console_gaps(saved))
                self.assertEqual(saved["consoles"], [l.path for l in listeners])
                for replay in (False, True):
                    if replay:
                        rejudge.rejudge(rig, only=["16.1"])
                    self.assertEqual(rig.read_json("verdicts.json", {})["16.1"]["verdict"], judge.FAILED)

    def test_recovering_console_recurrences_counts_each_current_log_line_once(self):
        from pathlib import Path
        from unittest.mock import Mock, patch
        import rig as rigmod
        for when in ("listener stop", "before write", "after write"):
            with self.subTest(when=when), tempfile.TemporaryDirectory() as folder:
                rig = rigmod.Rig("offline", folder, results_path=os.path.join(folder, "R.md"))
                original = KeyboardInterrupt(when)
                text = "not loaded: the scenes in no PSET could not be kept"
                files = []
                for port, name, count in ((norns.LUA_PORT, "matron", 2), (norns.SC_PORT, "sclang", 1)):
                    path = Path(folder) / (name + ".txt")
                    path.write_text(("1.2 " + text + "\n") * count)
                    files.append(path.name)
                    rig.listeners.append(Mock(port=port, path=str(path)))
                if when == "listener stop":
                    rig.listeners[1].stop.side_effect = [original, None]
                register = rig.recurrence
                attempted = []
                def file_recurrence(issue, what, path):
                    attempted.append(path)
                    if when == "before write" and len(attempted) == 2:
                        raise original
                    register(issue, what, path)
                    if when == "after write" and len(attempted) == 2:
                        raise original
                with patch.object(rig, "recurrence", file_recurrence), self.assertRaises(KeyboardInterrupt) as caught:
                    section16.finish_reverb_case(rig, self.hold(), "reverb-hold", "16.1", judge.reverb_hold, False)
                self.assertIs(caught.exception, original)
                entries = rig.read_json("recurrences.json", {}).get("#1385", [])
                ids = rig.read_json("evidence-ids.json", {})
                self.assertEqual([e["evidence"] for e in entries], [files[0], files[0], files[1]])
                for entry in entries:
                    path = entry["evidence"]
                    self.assertEqual(entry["files"], [{"path": path, "id": ids[path]}])

    def test_public_interrupted_live_triplets_keep_only_this_attempts_finished_arms(self):
        from unittest.mock import Mock, patch
        import rejudge
        import rig as rigmod

        for item, name, collect in (("16.1", "reverb-hold", section16.reverb_hold),
                                    ("16.2", "reverb-moves", section16.reverb_moves)):
            with tempfile.TemporaryDirectory() as folder:
                rig = rigmod.Rig("offline", folder, results_path=os.path.join(folder, "R.md"))
                prior_captures = set()
                # Retry the same case, interrupting progressively earlier each time.
                for stop in ("after", "delayed", "unchanged", "between", "normal"):
                    with self.subTest(item=item, stop=stop):
                        finished = []
                        interrupt = KeyboardInterrupt(stop)

                        def acquire(_, trial, kind, shimmer):
                            if kind == stop:
                                raise interrupt
                            result = []
                            for side in (0, 1):
                                live = self.live(shimmer, side)
                                controls = live.pop("controls")
                                reading = live if kind == "normal" else controls[kind]
                                if item == "16.1" and kind == "normal" and not side:
                                    reading["clicks"] = 1  # deliberately counted fault
                                result.append(dict(reading, trial=trial, recording=trial + "-" + stop))
                            finished.append(kind)
                            return result

                        def sleep(seconds):
                            if ((stop == "between" and finished == ["normal"]) or
                                    (stop == "after" and finished == ["normal", "unchanged", "delayed"])):
                                raise interrupt

                        restore = Mock(side_effect=norns.RigError("restore unanswered"))
                        with patch.object(rig, "listen"), patch.object(rig, "quiet", return_value=([], [])) as quiet, \
                                patch("reverb_twins.capture", side_effect=interrupt), patch.object(section16.time, "sleep", sleep), patch.multiple(
                                    section16, begin=Mock(return_value={}), end=restore, sets=Mock(),
                                    toggle_tail_take=Mock(), unfrozen_tail=Mock(return_value=[{}, {}]), frozen_hold=Mock(return_value=[{}, {}]),
                                    small_reference_state=Mock(return_value={}), held_shown=Mock(return_value={}),
                                    frozen_events=Mock(return_value={"clock": {}, "channels": [{}, {}]}),
                                    released_live=acquire), self.assertRaises(KeyboardInterrupt) as raised:
                            collect(rig)
                        self.assertIs(raised.exception, interrupt)
                        restore.assert_called_once()
                        quiet.assert_called_once()
                        saved = rig.read_json("16/" + name + ".json", {})
                        self.assertIn("restore: restore unanswered", saved["acquisition_errors"])
                        capture = saved["live_captures"]["0" if item == "16.1" else "new_sound"]
                        self.assertNotIn(capture, prior_captures)
                        prior_captures.add(capture)
                        for side, row in enumerate((saved, saved["right_channel"])):
                            normal = (row["shimmers"]["0"].get("live", {}) if item == "16.1"
                                      else row.get("new_sound", {}).get("take", {}))
                            if not finished:
                                self.assertFalse(normal)
                                continue
                            self.assertEqual(set(normal.get("controls", {})), set(finished[1:]))
                            for kind in finished:
                                arm = normal if kind == "normal" else normal["controls"][kind]
                                self.assertEqual((arm["kind"], arm["capture"], arm["channel"]), (kind, capture, side))
                                self.assertEqual(arm["recording"], arm["trial"] + "-" + stop)
                        expected = judge.FAILED if finished and item == "16.1" else judge.NOT_YET
                        for replay in (False, True):
                            if replay:
                                rejudge.rejudge(rig, only=[item])
                            verdict = rig.read_json("verdicts.json", {})[item]
                            self.assertEqual(verdict["verdict"], expected, verdict)
                            if expected == judge.FAILED:
                                self.assertIn("live take has 1 click", verdict["what"])

    def test_partial_stereo_controls_preserve_the_other_return_and_measured_leakage(self):
        from unittest.mock import patch
        actual = [self.live(), self.live()]
        controls = actual[0]["controls"], actual[1]["controls"]
        for reading in actual:
            del reading["controls"]
        with patch.object(section16.time, "sleep"), patch.object(section16, "released_live", side_effect=[
                actual, [c["unchanged"] for c in controls], [controls[0]["delayed"]]]):
            left, right = section16.live_with_controls(None, "fixture", 0, self.live()["capture"])
        moves = self.moves(new_sound={"take": left})
        moves["right_channel"]["new_sound"] = {"take": right}
        verdict, reason = judge.reverb_moves(moves)
        self.assertEqual(verdict, judge.NOT_YET, reason)
        self.assertNotIn("unqualified", reason.split("; right: ")[0])
        self.assertIn("unqualified", reason.split("; right: ")[1])
        right["frozen_rise_db"] = 10
        self.assertEqual(judge.reverb_moves(moves)[0], judge.FAILED)

    def test_b_bursts_at_the_start_middle_and_end_of_the_closed_gate_are_heard(self):
        rate = 16000
        for start in (6.50, 8.36, 11.25):
            def sample(n):
                t = n / rate
                b = min(1, max(0, (t - start) / .01), max(0, (start + .24 - t) / .01))
                b = max(b, min(1, max(0, (t - 12) / .01)))
                return .2 * ((1-b) * math.sin(2*math.pi*220*t) + b * math.sin(2*math.pi*990*t))
            signal = [sample(n) for n in range(21 * rate)]
            live = section16.live_figures(signal, rate, self.live())
            self.assertEqual(judge.reverb_hold(self.hold_with_live(live))[0], judge.FAILED, (start, live))
            self.assertEqual(judge.reverb_moves(self.moves(new_sound={"take": live}))[0], judge.FAILED, start)

    def test_a_short_loss_of_b_after_the_deadline_delays_the_live_return(self):
        rate = 16000
        def sample(n):
            t = n / rate
            b = t >= 12 and not 15.2 <= t < 15.44
            return .2 * math.sin(2 * math.pi * (990 if b else 220) * t)
        live = section16.live_figures([sample(n) for n in range(21 * rate)], rate, self.live())
        self.assertGreater(live["b_scan"]["back_s"], 3)
        self.assertEqual(judge.reverb_hold(self.hold_with_live(live))[0], judge.FAILED)

    def test_matched_whole_tail_retains_short_and_sustained_returns_and_their_absolute_levels(self):
        import rejudge
        # Use complete 10 ms periods. After the -40 dB crossing both returns can
        # have the same peak, even though one comes back much later and lasts.
        rate = 1000
        def trace(reference_dbfs, late):
            envelope = [0] * 10 + [-0.99 * i for i in range(42)] + [-50] * 200
            envelope[54] = -34
            if late:
                envelope[132:182] = [-34] * 50
            samples = [10 ** ((reference_dbfs + db) / 20) * (-1) ** n for db in envelope for n in range(10)]
            return wm.tail(samples, rate, 0.1)["after_crossing"]
        out = self.moves()
        state = {"frozen": 0, "size": .3, "damp": .5, "shimmer": 0}
        out["small_reference_state"] = {"before": state, "after": dict(state), "clock": self.stage_clock("small_reference")}
        out["size"].update(released_after=trace(-30, True), small_after=trace(-40, False),
                           release_tail_s=.41, tail_at_small_s=.41)
        out["size"]["released_after"]["fall_wav_s"] = 12
        out["size"]["small_after"]["fall_wav_s"] = 12
        run = next(rule for item, _, rule in rejudge.ENTRIES if item == "16.2")
        verdict, detail = run(None, json.loads(json.dumps(out)))
        self.assertEqual(verdict, judge.FAILED, detail)
        self.assertIn("matched size 0.3", detail)
        self.assertIn("51 windows in 2 runs", detail)
        self.assertIn("longest 0.500 s", detail)
        self.assertIn("last at 1.300 s", detail)
        self.assertIn("-64.00 dBFS", detail)
        self.assertIn("-74.00 dBFS", detail)
        self.assertIn("1 window in 1 run", detail)
        self.assertIn("+50 windows above", detail)
        self.assertIn("mean-square level difference over the common 2.420 s from the fall", detail)
        self.assertIn("small_after rebounded", detail)
        for key in ("released_after", "small_after"):
            levels = out["size"][key]["trace"]["levels_dbfs"]
            out["size"][key]["trace"]["levels_dbfs"] = levels[35:]
            verdict, detail = run(None, out)
            self.assertEqual(verdict, judge.FAILED)
            self.assertNotIn("matched size 0.3", detail, key)
            out["size"][key]["trace"]["levels_dbfs"] = levels
        for wrong_origin in (3.1, 3.85, None):
            out["size"]["small_after"]["fall_wav_s"] = wrong_origin
            self.assertNotIn("matched size 0.3", run(None, out)[1])
        out["size"]["small_after"]["fall_wav_s"] = 12
        for early_or_ambiguous in (6, 11.00):
            out["size"]["released_after"]["fall_wav_s"] = early_or_ambiguous
            self.assertNotIn("matched size 0.3", run(None, out)[1])
        out["size"]["released_after"]["fall_wav_s"] = 12
        out["small_reference_state"]["after"]["size"] = .8
        verdict, detail = run(None, out)
        self.assertEqual(verdict, judge.FAILED, detail)
        self.assertNotIn("matched size 0.3", detail)
        self.assertIn("size 0.3 comparison unverified", detail)
        self.assertIn("51 windows in 2 runs", detail)
        out["small_reference_state"]["after"]["size"] = .3
        out["stage_clocks"]["size"]["events"][-1][1] = None
        self.assertNotIn("matched size 0.3", run(None, out)[1])
        out["stage_clocks"]["size"] = self.stage_clock("size")
        # A truncated saved envelope cannot be compared using the original watch duration.
        out["size"]["small_after"]["trace"]["levels_dbfs"].pop()
        self.assertNotIn("matched size 0.3", run(None, out)[1])
        del out["size"]["small_after"]
        self.assertIn("released_after rebounded", judge.reverb_moves(out)[1])

    def test_ordinary_reference_node_readbacks_bracket_the_small_take_in_normal_collection(self):
        from unittest.mock import Mock, patch
        calls = []
        def read(_, key, value):
            calls.append(key)
            return value
        def reference(_, measurements, capture, leg, name, seconds):
            calls.append(name)
            measurements["reference_channels"] = [{}, {}]
        def stages(_, name, kind):
            if kind == "small_reference":
                calls.append(name)
            channel = {"figures": [None] * (5 if kind == "damp" else 2), "clicks": 0, "after": {"fall_wav_s": 12}}
            return dict(channel, clock=self.stage_clock(kind), channels=[channel, channel])
        rig = Mock()
        rig.quiet.return_value = [], []
        with patch("reverb_twins.capture", return_value={}), patch.multiple(section16, begin=Mock(return_value={}), end=Mock(), sets=Mock(), frozen_events=stages,
                            held_shown=Mock(return_value={}), live_with_controls=Mock(return_value=[{}, {}]),
                            toggle_tail_take=reference, read_stage=read), patch.object(section16.time, "sleep"):
            section16.reverb_moves(rig)
        out = rig.save_json.call_args.args[2]
        self.assertEqual(calls, ["rm-tail", "frozen", "size", "damp", "shimmer", "rm-tail-small",
                                 "frozen", "size", "damp", "shimmer"])
        self.assertEqual(section16.size_tail_placements(out), (True, True))

    def test_each_acoustic_fall_is_placed_against_its_own_marked_release_or_stop(self):
        from unittest.mock import Mock, patch
        class Clock:
            now = 100.
            def monotonic(self): return self.now
            def sleep(self, delay): self.now += delay
        for kind, after_action in (("size", False), ("small_reference", False), ("size", True), ("small_reference", True)):
            clock = Clock()
            zero = clock.now
            marks, changes = [], []
            def marker(rig):
                start = clock.now
                marks.extend([(start - zero, .05), (start + 1 - zero, .05)])
                clock.sleep(1.1)
                return (start, start + .05)
            def set_control(rig, **values):
                changes.append((values, clock.now - zero))
            def finish(rig, seconds):
                rate = 4000
                action = {"reverb_freeze": 0} if kind == "size" else {"stopped": 1}
                applied = next(t for value, t in changes if value == action)
                decay = applied + .3 if after_action else applied - 3
                samples = [.1 * math.cos(math.tau * 250 * i / rate) * 10 ** -max(0, i/rate-decay)
                           for i in range(seconds * rate)]
                return rate, [samples, samples], {"channels": [{"clicks": marks}] * 2}
            rig = Mock()
            rig.record_start.side_effect = lambda sec, name: sec
            with patch.multiple(section16, time=clock, time_marker=marker, sets=set_control, finish_channels=finish,
                                read_stage=lambda rig, name, expected: expected, play=Mock(),
                                stop=lambda rig: set_control(rig, stopped=1)):
                capture = section16.frozen_events(rig, "fixture", kind)
                take = dict(capture["channels"][0], clock=capture["clock"])
            out = self.moves()
            # Hold the other capture fixed at a verified post-action fall.
            verified = dict(take["after"], fall_wav_s=12)
            out["size"].update(released_after=verified, small_after=verified,
                               release_tail_s=take["tail_s"], tail_at_small_s=take["tail_s"])
            state = {"size": .3, "frozen": 0, "shimmer": 0, "damp": .5}
            out["small_reference_state"] = {"before": state, "after": state, "clock": self.stage_clock("small_reference")}
            if kind == "size":
                out["stage_clocks"]["size"] = take["clock"]
                out["size"]["released_after"] = take["after"]
            else:
                out["small_reference_state"]["clock"] = take["clock"]
                out["size"]["small_after"] = take["after"]
            self.assertEqual("matched size 0.3" in judge.reverb_moves(out)[1], after_action, kind)

    def test_whole_tail_with_no_crossing_keeps_its_duration_and_final_absolute_level(self):
        rate = 1000
        tail = wm.tail([.1] * 100 + [.02] * 3000, rate, .1)
        out = self.moves(size={"released_after": tail["after_crossing"], "release_tail_s": None})
        verdict, detail = judge.reverb_moves(out)
        self.assertEqual(verdict, judge.NOT_YET, detail)
        self.assertIn("released tail: no -40 dB crossing in 3.000 s", detail)
        self.assertIn("final -33.98 dBFS", detail)
        self.assertIn("size 0.3 comparison unverified", detail)

    def test_a_tail_that_recovers_after_minus_40_fails_the_size_glide(self):
        rate = 8000
        def sample(n):
            t = n / rate
            db = 0 if t < 1 else (-45 * (t-1) if t < 2 else min(-8, -45 + 100 * (t-2)))
            return .2 * 10**(db / 20) * math.sin(2*math.pi*300*t)
        signal = [sample(n) for n in range(8 * rate)]
        tail = wm.tail(signal, rate, 1.0)
        size = {"release_tail_s": section16.tail_seconds(tail), "release_drop_db": tail["max_drop_db"],
                "release_cut": tail["cut"], "released_after": tail.get("after_crossing")}
        self.assertEqual(judge.reverb_moves(self.moves(size=size))[0], judge.FAILED)
        self.assertEqual(judge.reverb_moves(self.moves(size={"released_after": None}))[0], judge.NOT_YET)
        for key in ("released_after", "small_after", "large_after"):
            self.assertEqual(judge.reverb_moves(self.moves(size={key: {"seconds": .1, "peak_db": -40}}))[0],
                             judge.NOT_YET)
            self.assertEqual(judge.reverb_moves(self.moves(size={key: {"seconds": 5, "peak_db": -8}}))[0],
                             judge.FAILED)

    def test_recording_clocks_must_agree_across_the_live_take(self):
        # Each pair has a server-confirmed time interval on the workstation.
        # A lost buffer between the markers moves the closing interval clear
        # of the first, although both pairs remain exactly a second apart.
        origin = section16.clock_origin((2, 3), (12, 12.1), (22, 23), (32.04, 32.08))
        self.assertAlmostEqual(origin[0], 10.0)
        self.assertAlmostEqual(origin[1], 10.1)
        self.assertIsNone(section16.clock_origin((2, 3), (12, 12.1), (21, 22), (32.04, 32.08)))

    def test_a_point_estimate_inside_the_deadline_needs_its_uncertainty(self):
        self.assertEqual(judge.reverb_hold(self.hold(live={"back_s": 3, "clock_error_s": 0.05}))[0],
                         judge.NOT_YET)
        self.assertEqual(judge.reverb_hold(self.hold(live={"clicks": None}))[0], judge.NOT_YET)
        self.assertEqual(judge.reverb_hold(self.hold(release_cut=None))[0], judge.NOT_YET)

    def test_clock_pair_must_be_recorded_on_both_channels_before_the_voices(self):
        def read(left, right):
            return section16.clock_pair({"channels": [{"clicks": left}, {"clicks": right}]}, 4)
        marks = [[2, 0.05], [3, 0.05]]
        self.assertEqual(read(marks + [[7, 0.05]], marks), (2, 3))
        self.assertIsNone(read([], marks))
        self.assertIsNone(read([[5, 0.05], [6, 0.05]], marks))
        self.assertIsNone(read([[1, 0.05], [2, 0.05]], marks))

    def test_an_excursion_can_have_no_net_trend(self):
        for key in ("level_range_db", "tilt_range_db"):
            self.assertEqual(judge.reverb_hold(self.hold(hold={key: 30.0}))[0], judge.FAILED, key)
        out = self.hold()
        out["click_proof"]["clicks"] = []
        self.assertEqual(judge.reverb_hold(out)[0], judge.FAILED)
        out["click_proof"]["clicks"] = [[1.0, 0.05], [2.7, 0.05]]
        self.assertEqual(judge.reverb_hold(out)[0], judge.FAILED)
        del out["click_proof"]["clicks"]
        self.assertEqual(judge.reverb_hold(out)[0], judge.NOT_YET)

    def test_the_size_row_evidence_contains_only_texts_on_its_own_baseline(self):
        page = [{"y": 20, "text": "time"}, {"y": 20, "text": "held"}, {"y": 40, "text": "size"},
                {"y": 40, "text": "0.30"}]
        self.assertEqual(section16.size_row(page), ["size", "0.30"])
        self.assertFalse(section16.size_row(page[:2]))
        page.append({"y": 40, "text": "held"})
        self.assertIn("held", section16.size_row(page))

    def test_a_late_cut_differs_from_a_smooth_tail_of_the_same_duration(self):
        signal = decaying(2, 0.5, 1.5)
        cut = sine(300, 1.5, amp=0.2) + [0.0] * (RATE // 2)
        smooth_tail = wm.tail(signal, RATE, 0.5)
        cut_tail = wm.tail(cut, RATE, 0.5)
        self.assertAlmostEqual(smooth_tail["seconds_to_minus_40_db"], cut_tail["seconds_to_minus_40_db"], delta=0.02)
        self.assertLess(smooth_tail["max_drop_db"], 2)
        self.assertGreater(cut_tail["max_drop_db"], 30)

    def test_a_reference_tail_that_never_falls_40_db_has_no_decay_time(self):
        rate = 8000
        signal = [0.2 * math.sin(2 * math.pi * 220 * n / rate) for n in range(2 * rate)]
        self.assertFalse(wm.tail(signal, rate, 1)["reached"])
        self.assertTrue(wm.tail(signal[:rate] + [0] * rate, rate, 1)["reached"])

    def test_a_mid_hold_fade_that_recovers_has_a_large_range_and_flat_slope(self):
        rate = 8000
        signal = [gain * 0.2 * math.sin(2 * math.pi * 220 * n / rate)
                  for gain in (1, 0.1, 0.1, 1) for n in range(2 * rate)]
        trend = wm.hold_trend(signal, rate, window_s=2)
        self.assertLess(abs(trend["level_per_min"]), 0.01)
        self.assertGreater(trend["level_range_db"], 19)

    def test_a_size_turn_needs_two_read_rows_and_a_normal_tail_at_the_new_size(self):
        for change, expected in (({"size": {"release_tail_s": 0, "release_cut": True}}, judge.FAILED),
                                 ({"size": {"release_tail_s": 0.03}}, judge.FAILED),
                                 ({"size": {"release_drop_db": 30}}, judge.FAILED),
                                 ({"size": {"release_drop_db": None}}, judge.NOT_YET),
                                 ({"size": {"tail_at_size_s": None}}, judge.NOT_YET),
                                 ({"size": {"tail_at_small_s": None}}, judge.NOT_YET),
                                 ({"held": {"unfrozen_row": []}}, judge.NOT_YET),
                                 ({"held": {"frozen_row": ["size", "0.8"]}}, judge.FAILED),
                                 ({"held": {"unfrozen_row": ["size", "held", "0.3"]}}, judge.FAILED)):
            self.assertEqual(judge.reverb_moves(self.moves(**change))[0], expected, change)

    def hold(self, **change):
        trial = {"hold": {"seconds": 58.0, "windows": 29, "level_per_min": 0.1, "tilt_per_min": -0.3,
                          "level_range_db": 0.2, "tilt_range_db": 2.0},
                 "clicks": 0, "release_tail_s": 1.8, "release_cut": False,
                 "control": {"tail_s": 1.7, "cut": False, "hold": {"seconds": 1.5, "level_per_min": -1500.0,
                                                                    "tilt_per_min": 300.0}},
                 "live": self.live()}
        shimmer_on = dict(trial, live=self.live(shimmer=1))
        right_shimmers = {str(i): dict(copy.deepcopy(trial), live=self.live(i, side=1)) for i in (0, 1)}
        for key, value in change.items():
            shimmer_on[key] = dict(shimmer_on[key], **value) if isinstance(value, dict) else value
        proof = {"pair": True, "amplitude": 0.05, "clicks": [[2, 0.05], [3, 0.05]]}
        right = {"shimmers": right_shimmers, "click_proof": copy.deepcopy(proof)}
        return {"console_coverage": observed_consoles(), "shimmers": {"0": trial, "1": shimmer_on}, "click_proof": proof,
                "right_channel": right, "live_captures": {str(i): self.live(i)["capture"] for i in (0, 1)}, "faults": []}

    def test_16_1_a_minute_s_hold_with_clean_edges_and_normal_tails_passes(self):
        verdict, what = judge.reverb_hold(self.hold())
        self.assertEqual(verdict, judge.PASSED, what)

    def test_16_1_fails_on_each_broken_part(self):
        for change, words in ((dict(hold={"level_per_min": -3.0}), "fades"),
                              (dict(hold={"tilt_per_min": 4.0}), "brightens or dulls"),
                              (dict(clicks=2), "click"),
                              (dict(release_cut=True), "normal tail"),
                              (dict(release_tail_s=6.0), "normal tail"),
                              (dict(live={"grid": dict(self.live()["grid"], back_s=[4, 4.5])}), "live reverb"),
                              (dict(control={"hold": {"seconds": 1.5, "level_per_min": 0.2, "tilt_per_min": 0.1}}),
                               "blind"),
                              (dict(live={"frozen_distance_db": 1.0}), "blind")):
            verdict, what = judge.reverb_hold(self.hold(**change))
            self.assertEqual(verdict, judge.FAILED, (change, what))
            self.assertIn(words, what)
            self.assertIn("shimmer 1", what)
        out = self.hold()
        out["click_proof"] = {"pair": False, "amplitude": 0.05, "clicks": []}
        self.assertIn("blind", judge.reverb_hold(out)[1])

    def test_16_1_reports_independent_faults_with_incomplete_trials(self):
        for missing in ("release_tail_s", "live", "other shimmer", "click proof"):
            for broken in (False, True):
                with self.subTest(missing=missing, broken=broken):
                    out = self.hold()
                    trial = out["shimmers"]["1"]
                    if broken:
                        trial["clicks"] = 2
                        trial["hold"] = dict(trial["hold"], level_range_db=30)
                    if missing == "click proof":
                        del out["click_proof"]
                    elif missing == "other shimmer":
                        del out["shimmers"]["0"]
                    else:
                        del trial[missing]
                    verdict, reason = judge.reverb_hold(out)
                    self.assertEqual(verdict, judge.FAILED if broken else judge.NOT_YET, reason)
                    for marker in (("click", "frozen level moved") if broken else ()):
                        self.assertIn(marker, reason)
                    self.assertIn({"other shimmer": "shimmer 0", "release_tail_s": "tail",
                                   "click proof": "proof", "live": "live"}[missing], reason)

    def test_rejudge_keeps_only_the_measured_scope_of_old_reverb_evidence(self):
        for judge_case, fixture in ((judge.reverb_hold, self.hold), (judge.reverb_moves, self.moves)):
            historical = fixture()
            historical.pop("right_channel", None)
            self.assertEqual(judge_case(historical)[0], judge.NOT_YET)
            if judge_case == judge.reverb_hold:
                historical["shimmers"]["0"]["clicks"] = 2
            else:
                historical["size"]["released_after"]["peak_db"] = -10
            state, reason = judge_case(historical)
            self.assertEqual(state, judge.FAILED, reason)
            self.assertIn("right", reason)

    def test_right_only_hold_excursion_survives_stereo_capture_and_json_replay(self):
        from unittest.mock import patch
        from types import SimpleNamespace
        from unittest.mock import Mock
        import rejudge
        import rig as rigmod
        rate = 8000
        signal = [.1 * (math.cos(math.tau * 220 * n / rate) + .3 * math.cos(math.tau * 2000 * n / rate))
                  * 10 ** -max(0, n / rate - 64) for n in range(76 * rate)]
        moved = [value * 10 ** (-max(0, 30 - abs(n / rate - 32) * 1.5) / 20)
                 for n, value in enumerate(signal)]
        summary = {"channels": [{"clicks": []}, {"clicks": []}]}
        rig = SimpleNamespace(record_start=lambda *_: 0)
        for channels, fault in (([signal, moved], 1), ([moved, signal], 0)):
            with patch.object(section16, "finish_channels", return_value=(rate, channels, summary)), \
                    patch.object(section16, "play"), patch.object(section16, "stop"), \
                    patch.object(section16, "wait_until"), patch.object(section16.time, "sleep"), \
                    patch.object(section16, "sets", side_effect=[4, 64]):
                held = section16.frozen_hold(rig, "fixture")
            self.assertGreater(held[fault]["hold"]["level_range_db"], 28)
            self.assertLess(held[1-fault]["hold"]["level_range_db"], 0.1)
            trial = self.hold()["shimmers"]["0"]
            refs = [dict(trial["control"], tail_s=row["release_tail_s"]) for row in held]
            proof = self.hold()["click_proof"]
            with tempfile.TemporaryDirectory() as folder:
                capture = rigmod.Rig("offline", folder, results_path=os.path.join(folder, "R.md"))
                with patch.object(capture, "listen"), patch.object(capture, "quiet", return_value=([], [])), \
                        patch.object(section16.time, "sleep"), patch.multiple(
                            section16, begin=Mock(return_value={}), end=Mock(), sets=Mock(),
                            unfrozen_tail=Mock(return_value=refs), frozen_hold=Mock(side_effect=[[trial, trial], held]),
                            released_live=lambda rig, name, kind, shimmer: [
                                self.live(shimmer, i) if kind == "normal" else self.live(shimmer, i)["controls"][kind]
                                for i in (0, 1)],
                            click_proof=Mock(return_value=[proof, proof])):
                    section16.reverb_hold(capture)
                saved = capture.read_json("16/reverb-hold.json", {})
                for i, channel in enumerate((saved, saved["right_channel"])):
                    self.assertEqual(channel["shimmers"]["1"]["hold"], held[i]["hold"])
                for attempt in ("first", "rejudge"):
                    if attempt == "rejudge":
                        rejudge.rejudge(capture, only=["16.1"])
                    row = capture.read_json("verdicts.json", {})["16.1"]
                    self.assertEqual(row["verdict"], judge.FAILED, row)
                    details = row["what"].split("; right: ")
                    self.assertIn("shimmer 1: frozen level moved", details[fault])
                    self.assertNotIn("frozen level moved", details[1-fault])

    def test_16_1_short_or_missing_evidence_is_not_yet(self):
        self.assertEqual(judge.reverb_hold(self.hold(hold={"seconds": 20.0}))[0], judge.NOT_YET)
        out = self.hold()
        del out["shimmers"]["1"]
        self.assertEqual(judge.reverb_hold(out)[0], judge.NOT_YET)
        self.assertEqual(judge.reverb_hold({})[0], judge.NOT_YET)
        out = self.hold()
        del out["click_proof"]
        self.assertEqual(judge.reverb_hold(out)[0], judge.NOT_YET)
        # the live take's entry of the new sound not found: its figures were not read, never a failure
        verdict, what = judge.reverb_hold(self.hold(live={"entered_s": None, "back_s": None, "clicks": 0,
                                                          "frozen_distance_db": None}))
        self.assertEqual(verdict, judge.NOT_YET, what)
        self.assertIn("new sound's entry not found", what)

    def fdn_capture(self):
        return {"capture": "d" * 32, "unit": "unit-test", "commit": "e" * 40}

    def matched_fdn(self):
        import reverb_twins
        record = {"kind": reverb_twins.PROOF, "graph": reverb_twins.GRAPH, "rate": 48000,
                  "definition_sha256": "a" * 64, "block_size": 64, "server": "scsynth 3.14.1",
                  "binary_path": "/usr/bin/scsynth", "cases": {}, **self.fdn_capture()}
        for name in reverb_twins.CASES:
            side = {"prehistory": "b" * 64}
            for stage in reverb_twins.STAGES:
                sign = (name == "held") - (name == "reverse")
                tilt = {"dark": -3, "bright": 3}.get(stage, 0) * sign
                side[stage] = {"level_db": -37 if name == "live" and stage == "size" else -40,
                               "tilt_db": tilt, "low_over_background_db": 60, "high_over_background_db": 75}
            record["cases"][name] = {"channels": [side, copy.deepcopy(side)], "wav_sha256": "6" * 64, "score_sha256": "7" * 64}
        return record

    # Tests of other 16.2 controls supply the already verified large-stop placement.
    def moves_after_stop(self, out):
        return judge.reverb_moves(out, [{"placement": "after stop"}] * 2)

    def stub_large_placement(self):
        from unittest.mock import patch
        self.enterContext(patch("large_reference.placements", return_value=[{"placement": "after stop"}] * 2))

    def moves(self, **change):
        out = {"console_coverage": observed_consoles(), "size": {"frozen_change": {"level_db": 0.1, "tilt_db": 0.2}, "control_change": {"level_db": -4.0,
                                                                                           "tilt_db": -2.0},
                        "release_tail_s": 0.9, "release_cut": False, "tail_at_size_s": 1.8, "tail_at_small_s": 0.85,
                        "reference_cut": False, "small_cut": False, "release_drop_db": 3.5,
                        "small_drop_db": 4, "clicks": 0, "released_after": {"seconds": 4, "peak_db": -39},
                        "small_after": {"seconds": 3.5, "peak_db": -38}, "large_after": {"seconds": 3, "peak_db": -40}},
               "held": {"frozen_row": ["size", "held", "0.3"], "unfrozen_row": ["size", "0.3"]},
               "damp": {"tilt": {"0.5": -10.0, "0.9": -16.0, "0.1": -6.0, "back": -10.2},
                        "level": {"0.5": -30.0, "back": -30.1}},
               "shimmer": {"frozen_change": {"level_db": 0.1, "band_db": 0.8}, "control_change": {"band_db": 9.0}},
               "new_sound": {"take": self.live()},
               "faults": []}
        out["matched_fdn"] = self.matched_fdn()
        out["fdn_capture"] = self.fdn_capture()
        out["stage_clocks"] = {kind: self.stage_clock(kind) for kind in
                               ("size", "damp", "size_control", "shimmer_control")}
        out["small_reference_state"] = {"before": dict(section16.SMALL_REFERENCE), "after": dict(section16.SMALL_REFERENCE),
                                        "clock": self.stage_clock("small_reference")}
        out["size"]["small_after"]["fall_wav_s"] = 6.6
        out["size"]["released_after"]["fall_wav_s"] = 13.6
        out["right_channel"] = copy.deepcopy({k: out[k] for k in ("size", "damp", "shimmer")})
        out["right_channel"]["new_sound"] = {"take": self.live(side=1)}
        out["live_captures"] = {"new_sound": self.live()["capture"]}
        for key, value in change.items():
            out[key] = dict(out[key], **value) if isinstance(value, dict) else value
        return out

    def test_16_2_collector_separates_applied_shimmer_from_late_decay(self):
        from unittest.mock import patch

        class Clock:
            now = 80.0

            def monotonic(self):
                return self.now

            def monotonic_ns(self):
                return round(self.now * 1e9)

            time = monotonic

            def sleep(self, seconds):
                self.now += seconds

        class Rig:
            def __init__(self, leaks, missed):
                self.device, self.clock = self, Clock()
                self.state = dict(section16.STAGE_BASELINE, playing=0)
                self.leaks, self.missed, self.marks, self.commands = leaks, missed, [], []

            def record_start(self, duration, name):
                self.sample_zero = self.clock.now + 1.35  # recorder starts late
                return duration

            def report(self, code, *_):
                if "toggle_voice" in code:
                    self.played = self.clock.now - self.sample_zero
                    self.state["playing"] = 1
                elif "rig.stop_all()" in code:
                    self.stopped = self.clock.now - self.sample_zero
                    self.state["playing"] = 0
                else:
                    param, value = re.search(r'params:set\("([^"]+)", ([\d.]+)\)', code).groups()
                    name = next(k for k, v in section16.STAGE_PARAMS.items() if v == param)
                    self.clock.sleep(0.12)
                    self.state[name] = float(value)
                    self.commands.append((self.clock.now - self.sample_zero, name, float(value)))

            def sc(self, code, wait, until):
                if until == "rig-clock-ended":
                    self.clock.sleep(0.15)
                    t = self.clock.now - self.sample_zero
                    self.marks.extend([(t, 0.05), (t + 1, 0.05)])
                    self.clock.sleep(1.05)
                    return until
                if "voiceRunning" in code:
                    value = self.state["playing"]
                    if ".not" in code:
                        value = 1 - value
                else:
                    key = re.search(r"control=\\(\w+)", code)[1]
                    value = self.state[key]
                    if self.commands and self.commands[-1][1:] == self.missed and self.missed[0] == key:
                        return ""
                self.clock.sleep(0.04)
                return until + str(value) + "\n"

            def finish(self, _, seconds):
                rate = 8192
                enable = next(t for t, k, v in self.commands if k == "shimmer" and v == 1)
                release = next((t for t, k, v in self.commands if k == "frozen" and v == 0), None)
                # Post-release sound changes immediately, but its level falls 1.5 s later.
                signals = [[], []]
                for frame in range(seconds * rate):
                    t = frame / rate
                    decay = 1 if release is None or t < release + 1.5 else 0.1
                    for i, signal in enumerate(signals):
                        enters = enable if self.leaks == i or release is None else release
                        tone = math.sin(2 * math.pi * 256 * t)
                        if t >= enters:
                            tone += math.sin(2 * math.pi * 2048 * t)
                        end = release + 4 if release is not None else self.stopped + 2
                        signal.append(0.1 * tone * decay if self.played <= t <= end else 0)
                for signal in signals:
                    for t, amp in self.marks:
                        signal[round(t * rate)] += amp
                return rate, signals, {"channels": [{"clicks": wm.clicks(signal, rate)} for signal in signals]}

        def collect(kind, leaks=None, missed=None):
            rig = Rig(leaks, missed)
            with patch.object(section16, "time", rig.clock), patch.object(section16, "finish_channels", rig.finish):
                return section16.frozen_events(rig, "fixture", kind)

        live = collect("shimmer_control")
        controls = [section16.stage_change(row["figures"]) for row in live["channels"]]
        self.assertTrue(all(control["band_db"] > judge.SAME_BAND_DB for control in controls))
        for leaks, missed, expected in [(None, None, judge.PASSED), (0, None, judge.FAILED), (1, None, judge.FAILED),
                                        (None, ("frozen", 0), judge.NOT_YET), (1, ("frozen", 0), judge.FAILED)]:
            taken = collect("damp", leaks, missed)
            out = self.moves()
            for i, row in enumerate((out, out["right_channel"])):
                change = section16.stage_change(taken["channels"][i]["figures"][-2:])
                row["shimmer"].update(frozen_change=change, control_change=controls[i])
            out["stage_clocks"].update(damp=taken["clock"], shimmer_control=live["clock"])
            verdict, what = self.moves_after_stop(json.loads(json.dumps(out)))
            self.assertEqual(verdict, expected, what)
            if leaks is not None:
                self.assertIn(("right" if leaks else "left") + ": shimmer added to the frozen tail", what)
        taken = collect("damp", missed=("damp", 0.9))
        for row in taken["channels"]:
            self.assertEqual([bool(f) for f in row["figures"]], [True, False, True, True, True])

    def test_moves_step_saves_channel_specific_tails_stages_and_new_sound(self):
        from unittest.mock import Mock, patch
        import rejudge
        import rig as rigmod
        def stage_capture(rig, name, kind):
            if kind == "small_reference":
                return {"clock": self.stage_clock(kind), "channels": tails(rig, name)}
            channels = []
            for side in range(2):
                base = {"level_db": -20, "tilt_db": -10, "bands_db": [-20, -18]}
                changes = {"size": [{}, {}], "size_control": [{}, {"level_db": -24}],
                           "shimmer_control": [{}, {"bands_db": [-20, -8]}],
                           "damp": [{}, {"tilt_db": -16}, {"tilt_db": -6}, {}, {"bands_db": [-20, -18 + 15 * side]}]}
                channels.append({"figures": [dict(base, **stage) for stage in changes[kind]], "clicks": 0,
                                 "cut": False, "tail_s": .9 + .1 * side, "drop_db": 2,
                                 "after": {"seconds": 2, "peak_db": -40}})
            return {"channels": channels, "clock": self.stage_clock(kind)}

        def tails(rig, name):
            duration = .85 if name.endswith("small") else 1.8
            return [{"tail_s": duration + .1 * side, "cut": False, "drop_db": 2,
                     "after": {"seconds": 3, "peak_db": -38 - side}} for side in range(2)]
        def companion(rig, capture_id):
            record = self.matched_fdn()
            record.update(capture=capture_id, unit=rig.host, commit=rig.this_run()["commit"])
            return record
        with tempfile.TemporaryDirectory() as folder:
            capture = rigmod.Rig("offline", folder, results_path=os.path.join(folder, "R.md"))
            capture.write_json_atomic("expected.json", {"commit": "c" * 40})
            with patch("reverb_twins.capture", side_effect=companion), patch.object(capture, "listen"), patch.object(capture, "quiet", return_value=([], [])), \
                    patch.object(section16.time, "sleep"), patch.multiple(
                        section16, begin=Mock(return_value={}), end=Mock(), sets=Mock(),
                        toggle_tail_take=lambda r, m, c, l, n, t: m.update(reference_channels=tails(r, n)),
                        read_stage=lambda _, key, value: value,
                        held_shown=Mock(return_value=self.moves()["held"]), frozen_events=stage_capture,
                        released_live=lambda _, name, kind, shimmer: [
                            self.live(shimmer, 0), dict(self.live(shimmer, 1), grid=dict(self.live()["grid"], back_s=[4.5, 5]))
                        ] if kind == "normal" else [self.live(shimmer, i)["controls"][kind] for i in (0, 1)]):
                section16.reverb_moves(capture)
            saved = capture.read_json("16/reverb-moves.json", {})
            for i, channel in enumerate((saved, saved["right_channel"])):
                self.assertEqual(channel["size"]["release_tail_s"], .9 + .1 * i)
                self.assertEqual(channel["size"]["small_after"]["peak_db"], -38 - i)
                self.assertEqual(channel["shimmer"]["frozen_change"]["band_db"], 15 * i)
            rejudge.rejudge(capture, only=["16.2"])
            row = capture.read_json("verdicts.json", {})["16.2"]
            self.assertEqual(row["verdict"], judge.FAILED, row)
            left, right = row["what"].split("; right: ")
            for problem in ("shimmer added", "not back to the live reverb"):
                self.assertNotIn(problem, left)
                self.assertIn(problem, right)

    def test_stage_windows_use_recorded_clock_and_completed_commands(self):
        # host zero maps to WAV time -1.00 to -1.20 s. A level fall
        # at 24.5 would put the last span past the actual release at 23 s.
        clock = self.stage_clock("damp")
        clock["opening"] = [[1, 2], [2, 2.20]]
        clock["closing"] = [[30, 31], [31, 31.20]]
        spans, complete = section16.stage_windows(clock, "damp")
        self.assertTrue(complete)
        self.assertEqual(len(spans), 5)
        for i, (start, end) in enumerate(spans):
            self.assertAlmostEqual(start, clock["events"][i + 1][2][1] - 1 + .7)
            self.assertAlmostEqual(end, clock["events"][i + 2][2][0] - 1.2 - .3)
        for key in ("opening", "closing"):
            self.assertFalse(any(section16.stage_windows(dict(clock, **{key: None}), "damp")[0]))
        invalid = self.stage_clock("damp")
        invalid["events"][2][1] = .1  # the server had not applied dark yet
        spans, complete = section16.stage_windows(invalid, "damp")
        self.assertFalse(complete)
        self.assertEqual([bool(w) for w in spans], [True, False, True, True, True])
        self.assertFalse(any(section16.stage_windows(dict(clock, duration_s=22), "damp")[0]))
        self.assertFalse(any(section16.stage_windows(dict(clock, closing=[[30, 31], [32, 32.1]]), "damp")[0]))
        invalid = self.stage_clock("shimmer_control")
        invalid["baseline"]["frozen"] = 1
        self.assertFalse(any(section16.stage_windows(invalid, "shimmer_control")[0]))
        invalid = self.stage_clock("damp")
        invalid["events"][-2][2][1] = invalid["events"][-1][2][0] - 2.5
        spans, complete = section16.stage_windows(invalid, "damp")
        self.assertTrue(complete)
        self.assertEqual([bool(w) for w in spans], [True, True, True, True, False])

    @staticmethod
    def stage_clock(kind):
        if kind == "small_reference":
            clock = Section16.stage_clock("size")
            clock["baseline"]["size"] = .3
            clock["events"] = [["stopped", 1, [4.9, 5.0]]]
            return clock
        settings = {"size": [("frozen", 1), ("stopped", 1), ("size", .3), ("frozen", 0)],
                    "damp": [("frozen", 1), ("stopped", 1), ("damp", .9), ("damp", .1), ("damp", .5),
                             ("shimmer", 1), ("frozen", 0)],
                    "size_control": [("size", .8), ("size", .3), ("stopped", 1)],
                    "shimmer_control": [("shimmer", 0), ("shimmer", 1), ("stopped", 1)]}
        times = [4, 8, 12] if kind.endswith("_control") else [4, 4.5, 8, 12, 16, 20, 24]
        return {"opening": [[1, 2], [2, 2.05]], "closing": [[30, 31], [31, 31.05]],
                "duration_s": 32, "rate": 48000, "baseline": {"playing": 1, "frozen": 0, "size": .8,
                                                               "damp": .5, "shimmer": 0},
                "events": [[key, val, [t, t + .10]] for (key, val), t in zip(settings[kind], times)]}

    def test_16_2_uncalibrated_stages_are_pending_and_independent_tail_faults_still_fail(self):
        out = self.moves()
        out["stage_clocks"] = {}
        out["shimmer"]["frozen_change"]["band_db"] = 52.27
        verdict, what = judge.reverb_moves(out)
        self.assertEqual(verdict, judge.NOT_YET, what)
        self.assertIn("unplaced", what)
        out["size"]["released_after"] = {"seconds": 5, "peak_db": -30}
        del out["held"]
        self.assertEqual(judge.reverb_moves(out)[0], judge.FAILED)

    def test_16_2_late_readback_cannot_hide_an_earlier_bad_stage(self):
        for stage in ("0.9", "0.1", "back"):
            out = self.moves()
            out["stage_clocks"]["damp"]["events"][-1][1] = None
            part = {"0.9": "dark", "0.1": "bright", "back": "back"}[stage]
            out["matched_fdn"]["cases"]["held"]["channels"][0][part]["tilt_db"] = 5 if stage != "0.1" else -5
            verdict, what = judge.reverb_moves(out)
            self.assertEqual(verdict, judge.FAILED, (stage, what))
            self.assertIn("damp", what)
        out = self.moves()
        del out["stage_clocks"]["damp"]["events"][-2:]
        dark = out["matched_fdn"]["cases"]["held"]["channels"][0]["dark"]
        dark["tilt_db"] = 5
        self.assertEqual(judge.reverb_moves(out)[0], judge.FAILED)
        dark["tilt_db"] = -3
        self.assertEqual(judge.reverb_moves(out)[0], judge.NOT_YET)

    def test_16_2_nothing_moves_a_frozen_tail_but_damp_and_the_release(self):
        verdict, what = self.moves_after_stop(self.moves())
        self.assertEqual(verdict, judge.PASSED, what)

    def test_16_2_sequential_changes_need_same_state_controls(self):
        out = self.moves()
        out.pop("matched_fdn", None)
        out["size"]["frozen_change"]["tilt_db"] = 6
        out["damp"]["tilt"]["0.9"] += 14
        state, text = judge.reverb_moves(out)
        self.assertEqual(state, judge.NOT_YET, text)
        self.assertIn("same-state", text)
        out["size"]["release_cut"] = True
        self.assertEqual(judge.reverb_moves(out)[0], judge.FAILED)

    def test_16_2_compares_held_and_deliberately_responsive_or_reversed_controls(self):
        for case, stage, metric, wrong, marker in (
                ("heldSize", "size", "level_db", -30, "size turned"),
                ("live", "size", "level_db", -40, "blind"),
                ("held", "dark", "tilt_db", 0, "darken"),
                ("held", "bright", "tilt_db", -3, "brighten"),
                ("reverse", "dark", "tilt_db", -3, "opposite"),
                ("held", "back", "tilt_db", 4, "as before")):
            out = self.moves()
            out["matched_fdn"]["cases"][case]["channels"][0][stage][metric] = wrong
            state, text = judge.reverb_moves(out)
            self.assertEqual(state, judge.FAILED, text)
            self.assertIn(marker, text)
        out = self.moves()
        out["matched_fdn"]["cases"]["sham"]["channels"][0]["prehistory"] = "c" * 64
        self.assertEqual(judge.reverb_moves(out)[0], judge.NOT_YET)

    def test_matched_controls_require_one_fdn_in_the_complete_engine_tree(self):
        from unittest.mock import Mock
        import reverb_twins
        raw = "/g_queryTree.reply 0 1001 2 1018 -1 strataDelay 1071 -1 strataReverbFDN"
        for root, reply, reason in (
                (2202, raw, "root 1001 differs from engine root 2202"),
                (1001, raw.rsplit(" ", 1)[0], "engine tree unread"),
                (1001, raw.replace("strataReverbFDN", "strataMaster"), "observed 0 live high-tier FDNs"),
                (1001, raw.replace("strataDelay", "strataReverbFDN"), "observed 2 live high-tier FDNs")):
            with self.subTest(root=root, reply=reply):
                rig = Mock(host="unit-test")
                rig.device.sc.side_effect = lambda code, wait, until: f"{until}{root} {reply}\n"
                row = reverb_twins.capture(rig, "d" * 32)
                self.assertIn(reason, row["unread"])
                self.assertEqual(row["live_tree"], {"root": root, "reply": reply})
                self.assertEqual(row["cases"], {})
                rig.device.ssh.assert_not_called()
                rig.device.send.assert_not_called()

    def test_matched_controls_retain_the_first_failure_and_recovery_folder(self):
        from unittest.mock import Mock
        import reverb_twins
        folder = norns.home() + "/dust/audio/strata/rig/fdn-twins.Ab012345"
        rig = Mock(host="unit-test")
        rig.this_run.return_value = {"commit": "a" * 40}
        rig.device.ssh.side_effect = [folder, norns.RigError("cleanup connection lost")]
        rig.device.send.side_effect = norns.RigError("score upload unavailable")
        raw = "/g_queryTree.reply 0 1001 1 1012 2 1018 -1 strataDelay 1071 -1 strataReverbFDN"
        rig.device.sc.side_effect = lambda code, wait, until: until + "1001 " + raw + "\n"
        row = reverb_twins.capture(rig, "d" * 32)
        self.assertEqual(row["unread"], "score upload unavailable")
        self.assertEqual(row["live_tree"], {"root": 1001, "reply": raw})
        self.assertEqual(row["cleanup_error"], "cleanup connection lost")
        self.assertEqual(row["recovery_folder"], folder)

    def test_same_state_tone_measure_retains_both_bands_and_the_actual_prehistory(self):
        import reverb_twins
        rate = reverb_twins.RATE
        period = [(.1 * math.sin(2 * math.pi * 500 * i / rate)
                   + .1 * math.sin(2 * math.pi * 18000 * i / rate)) for i in range(96)]
        samples = period * (rate * 7 // len(period))
        measured = reverb_twins.measure(samples, rate)
        self.assertGreater(measured["dark"]["high_over_background_db"], 0)
        self.assertGreater(measured["dark"]["low_over_background_db"], 0)
        self.assertAlmostEqual(measured["back"]["tilt_db"], measured["dark"]["tilt_db"], places=8)
        samples[rate + 1] *= 2
        self.assertNotEqual(reverb_twins.measure(samples, rate)["prehistory"], measured["prehistory"])
        self.assertEqual(reverb_twins.measure(samples[:-rate], rate), {})

    def test_workstation_or_another_takes_score_cannot_certify_the_physical_row(self):
        for missing in ("capture", "score_sha256", "unit", "binary_path", "other take"):
            out = self.moves()
            echo = out["matched_fdn"]
            if missing == "score_sha256":
                echo["cases"]["held"].pop("score_sha256", None)
            elif missing == "other take":
                echo["capture"] = {"id": "d" * 32, "unit": "other", "commit": "c" * 40}
            else:
                echo.pop(missing, None)
            verdict, text = judge.reverb_moves(out)
            self.assertEqual(verdict, judge.NOT_YET, (missing, text))
            out["size"]["release_cut"] = True
            self.assertEqual(judge.reverb_moves(out)[0], judge.FAILED)

    def test_16_2_fails_on_each_broken_part(self):
        for change, words in ((dict(size={"release_tail_s": 2.0}), "size"),
                              (dict(size={"clicks": 1}), "click"),
                              (dict(held={"frozen_row": ["size", "0.3"]}), "held"),
                              (dict(held={"unfrozen_row": ["size", "held", "0.3"]}), "blind"),
                              (dict(shimmer={"frozen_change": {"level_db": 0.1, "band_db": 6.0}}), "shimmer"),
                              (dict(shimmer={"control_change": {"band_db": 0.5}}), "blind"),
                              (dict(new_sound={"take": dict(self.live(), frozen_rise_db=12.0)}), "new sound"),
                              (dict(new_sound={"take": dict(self.live(), live_rise_db=1.0)}), "blind")):
            verdict, what = judge.reverb_moves(self.moves(**change))
            self.assertEqual(verdict, judge.FAILED, (change, what))
            self.assertIn(words, what)

    def test_16_2_missing_evidence_is_not_yet(self):
        out = self.moves()
        del out["held"]
        self.assertEqual(judge.reverb_moves(out)[0], judge.NOT_YET)
        self.assertEqual(judge.reverb_moves({})[0], judge.NOT_YET)


class Section16Remaining(unittest.TestCase):
    def reading(self, frozen, bypass=0):
        return {"lua": frozen, "engine": frozen, "bypass": bypass}

    def transitions(self):
        return {"console_coverage": observed_consoles(), "tier": "high", "lift": {"before": self.reading(1), "bypassed": self.reading(0, 1),
                                        "after": self.reading(0), "held_db": -30, "lifted_db": -95, "recovered_db": -30},
                "psets": [{"bypass": b, "before": self.reading(1), "after": self.reading(1-b, b),
                           "before_db": -30, "after_db": -30 if not b else -95} for b in (0, 1)],
                "toggles": {"events": [[i/5, (i+1)%2] for i in range(10)],
                            "engine_events": [[i/5, (i+1)%2] for i in range(10)],
                            "end": self.reading(0), "clicks": 0, "tail_s": 1.5, "control_s": 1.4,
                            "cut": False, "control_cut": False, "after":{"seconds":2,"peak_db":-46},
                            "control_after":{"seconds":2,"peak_db":-46}},
                "restored": True, "faults": []}

    def test_transitions_require_sound_state_both_psets_and_measured_toggles(self):
        out = self.transitions()
        self.assertEqual(judge.reverb_transitions(out)[0], judge.NOT_YET)
        self.assertIn("controller", judge.reverb_transitions(out)[1])
        for change in ({"lift": dict(out["lift"], lifted_db=-30)}, {"lift": dict(out["lift"], held_db=-100)},
                       {"psets": [dict(out["psets"][0], after=self.reading(0)), out["psets"][1]]},
                       {"lift": dict(out["lift"], recovered_db=-99)},
                       {"toggles": dict(out["toggles"], engine_events=[[0,1],[.2,0]])},
                       {"toggles": dict(out["toggles"], engine_events=[[i*.4,(i+1)%2] for i in range(10)])},
                       {"toggles": dict(out["toggles"], clicks=1)}, {"toggles": dict(out["toggles"], cut=True)},
                       {"toggles": dict(out["toggles"], events=[[i * .35, (i+1)%2] for i in range(10)])},
                       {"restored": False}):
            self.assertEqual(judge.reverb_transitions(dict(out, **change))[0], judge.FAILED, change)
        for part in ("lift", "psets", "toggles", "restored"):
            self.assertEqual(judge.reverb_transitions(dict(out, **{part: None}))[0], judge.NOT_YET)
        self.assertEqual(judge.reverb_transitions({})[0], judge.NOT_YET)

    def cpu_case(self, frozen):
        graph = {"strataKarplus": 7, "strataGrainRing": 7, "strataVoiceMix": 7, "strataReverbFDN": 1}
        return {"frozen": frozen, "before": self.reading(frozen), "after": self.reading(frozen),
                "tree_before": graph, "tree_after": graph,
                "samples": [{"elapsed": i+1, "jack_cpu": 20 + frozen, "scsynth_cpu": 31 + frozen,
                             "scsynth_pid": "12", "xruns": 0} for i in range(20)]}

    def test_device_local_window_uses_real_read_times_and_only_two_xrun_reads(self):
        from unittest.mock import Mock
        import subprocess
        for readings in (True, False):
            rig = Mock()
            rig.device.ssh.return_value = "42 100"
            def matron(source, wait, until):
                # A 1.06-s delayed wake at second 15 mirrors Landing 14.
                setup = """
local now,reads=100,0
params={get=function() return 1 end}
local open=io.open
io.open=function(path)
  local row
  if path=="/proc/uptime" then row=tostring(now).." 50"
  elseif path=="/proc/42/stat" then
    local f={}; for i=3,22 do f[#f+1]=tostring(i==14 and math.floor(now*50) or i==22 and 321 or 0) end
    row="42 (scsynth) "..table.concat(f," ")
  else return open(path) end
  return {read=function(_,fmt) if fmt=="*n" then return tonumber(row:match("^%S+")) end; return row end,close=function() end}
end
clock={run=function(fn) fn() end,sleep=function(s) local t=now+s; now=t+(math.abs(t-115)<.0001 and 1.06 or 0) end}
_norns={audio_get_cpu_load=function() return 13 end,
  audio_get_xrun_count=function() reads=reads+1; return reads==1 and 90 or 8 end}
norns={menu={status=function() return false end}}
dofile("test/device/driver.lua")
"""
                run = subprocess.run(["lua","-"],input=setup+source+"\nassert(reads==2)",text=True,capture_output=True,
                                     cwd=norns.REPO,timeout=4)
                self.assertEqual(run.returncode,0,run.stderr)
                return run.stdout
            rig.device.lua.side_effect=matron
            result=section16.sample_window(rig,readings=readings)
            self.assertEqual(result["window_xruns"],8)
            self.assertEqual(result["before_xruns"],90)
            self.assertEqual(result["baseline"]["start_ticks"],321)
            self.assertEqual(len(result["samples"]),20 if readings else 1)
            if readings:
                self.assertAlmostEqual(result["samples"][14]["elapsed"],16.06)
                self.assertEqual(result["samples"][-1]["scsynth_cpu"],50)

    def test_observed_edge_xruns_survive_missing_cpu_and_a_late_read_is_identified(self):
        out={"tier":"high","board":"Raspberry Pi 4","restored":True,"faults":[],"windows":[self.cpu_case(1)]}
        case=out["windows"][0]
        case["samples"][14]["elapsed"]=16.06
        self.assertIn("window 1 sample 15",judge.reverb_cost(out)[1])
        case.update(sampling="matron-clock",window_xruns=8,samples=[])
        verdict, detail=judge.reverb_cost(out)
        self.assertEqual(verdict,judge.FAILED)
        self.assertIn("8 xruns",detail)

    def qualified_cpu_pairs(self, extra=None):
        out={"board":"Raspberry Pi 4", "tier":"high","restored":True,"faults":[],
             "windows":[self.cpu_case(i) for i in (0,1,1,0,0,1)]}
        for index,w in enumerate(out["windows"]):
            freeze=w["frozen"]
            base=100+index*23
            # The Strata subtree of the seven-voice physical Landing 14/17 snapshots.
            graph = dict(w["tree_before"], strataDelay=1, strataFastOffsets=1, strataFilter=3,
                         strataInput=1, strataMaster=1, strataMod=7, strataOutRingWrite=7,
                         strataRingWrite=8, strataTapPreMaster=1)
            graph.update(extra or {})
            names=[k for k,n in graph.items() for _ in range(n)]
            raw="/g_queryTree.reply 0 31 %d " % len(names) + " ".join("%d -1 %s" % (j+90,k) for j,k in enumerate(names))
            w["graph_before"]=w["graph_after"]={"root":31,"reply":raw}
            w.update(sampling="matron-clock",before_xruns=0,window_xruns=0,competing_reads=0,competing_xruns=0,
                     start_before=base,started=base,ending=base+20,ended=base+20,ticks_per_second=100,
                     baseline={"scsynth_pid":"12","start_ticks":31,"uptime":base,"read_end":base,"ticks":200,"lua_freeze":freeze})
            for i,s in enumerate(w["samples"],1):
                s.update(start_ticks=31,uptime=base+i,read_end=base+i,ticks=200+i*(31+freeze),lua_freeze=freeze)
                del s["xruns"]
        return out

    def test_paired_cpu_workload_includes_persistent_support_and_excludes_extra_synths(self):
        physical = self.qualified_cpu_pairs()
        _, detail = judge.reverb_cost(physical)
        for field in ("JACK", "scsynth"):
            self.assertIn(field + " paired changes", detail)
        for change in ({"strataGrainBuf": 1}, {"strataEnvelope": 1}, {"strataFilter": 4}, {"strataDelay": 0}):
            for missing_cpu in (False, True):
                with self.subTest(change=change, missing_cpu=missing_cpu):
                    out = self.qualified_cpu_pairs(change)
                    if missing_cpu:
                        del out["windows"][0]["samples"][0]["jack_cpu"]
                    verdict, detail = judge.reverb_cost(out)
                    self.assertEqual(verdict, judge.FAILED, detail)
                    self.assertIn(next(iter(change)), detail)
                    self.assertNotIn("paired changes", detail)

    def test_freeze_cost_retains_measurements_when_an_independent_field_is_absent(self):
        for issue in ("endpoint", "unknown request", "graph", "sample", "baseline"):
            with self.subTest(issue=issue):
                out = self.qualified_cpu_pairs()
                window = out["windows"][1]
                if issue == "endpoint":
                    window["before"].update(engine=0, lua=None)
                elif issue == "unknown request":
                    del window["frozen"]
                    window["before"].update(engine=0)
                elif issue == "graph":
                    del window["frozen"]
                    graph = dict(window["graph_after"])
                    graph["reply"] = graph["reply"].replace("strataKarplus", "strataOther")
                    window["graph_after"] = graph
                else:
                    observation = window["baseline"] if issue == "baseline" else window["samples"][-1]
                    observation["lua_freeze"] = 0
                    del window["samples"][0]["scsynth_cpu"]
                verdict, text = judge.reverb_cost(out)
                self.assertEqual(verdict, judge.FAILED, text)
                self.assertNotIn("paired changes", text)
                self.assertIn("unmeasured", text)

    def test_freeze_cost_rejects_negative_cpu_while_zero_is_a_reading(self):
        for value in (-1, 0):
            out = self.qualified_cpu_pairs()
            for sample in out["windows"][0]["samples"]:
                sample["jack_cpu"] = value
            _, text = judge.reverb_cost(out)
            self.assertEqual("JACK paired changes" in text, value == 0, text)
            self.assertEqual("scsynth paired changes" in text, value == 0, text)

    def test_local_cpu_pairs_require_the_observed_proc_intervals_process_and_counter(self):
        import copy
        out = self.qualified_cpu_pairs()
        self.assertIn("JACK paired changes",judge.reverb_cost(out)[1])
        for field,value in (("read_end",115.7),("ticks",1),("scsynth_cpu",98),("start_ticks",77),("lua_freeze",0)):
            broken=copy.deepcopy(out)
            broken["windows"][1]["samples"][14][field]=value
            self.assertNotIn("JACK paired changes",judge.reverb_cost(broken)[1],field)
        for mutate in (lambda windows: windows.__setitem__(3,copy.deepcopy(windows[0])),
                       lambda windows: windows[0]["graph_before"].update(root=32)):
            broken=copy.deepcopy(out)
            mutate(broken["windows"])
            self.assertNotIn("JACK paired changes",judge.reverb_cost(broken)[1])
        for when,field,value in (("before","engine",0),("after","bypass",1),("before","engine",None)):
            broken=copy.deepcopy(out)
            broken["windows"][1][when][field]=value
            self.assertNotIn("JACK paired changes",judge.reverb_cost(broken)[1])
        case=out["windows"][1]
        case.update(competing_reads=1,competing_xruns=11)
        verdict,detail=judge.reverb_cost(out)
        self.assertEqual(verdict,judge.FAILED)
        self.assertIn("11 xruns",detail)
        self.assertNotIn("JACK paired changes",detail)

    def test_cost_requires_three_pairs_and_live_server_nodes(self):
        out = {"tier": "high", "board": "Raspberry Pi 4 Model B", "windows": [self.cpu_case(x) for x in (0,1,1,0,0,1)],
               "restored": True, "faults": [], "rt_pool_kb": 8192}
        v, text = judge.reverb_cost(out)
        self.assertEqual(v, judge.NOT_YET)
        self.assertIn("legacy", text)
        self.assertNotIn("paired changes", text)
        self.assertIn("pool", text)
        self.assertIn("pair", judge.reverb_cost(dict(out, windows=out["windows"][:4]))[1])
        out["windows"][1]["tree_after"] = {"strataReverbFDN": 1}
        self.assertEqual(judge.reverb_cost(out)[0], judge.FAILED)
        self.assertEqual(judge.reverb_cost({})[0], judge.NOT_YET)

    def test_unverified_endpoint_or_xruns_withhold_cpu_pair_statistics(self):
        import copy
        base={"tier":"high","board":"Raspberry Pi 4","windows":[self.cpu_case(i) for i in (0,1,1,0,0,1)]}
        for change in (lambda w:w["before"].update(engine=0),lambda w:w["before"].pop("engine"),
                       lambda w:w["after"].update(bypass=1),lambda w:w["samples"][0].update(xruns=3)):
            out=copy.deepcopy(base)
            change(out["windows"][1])
            self.assertNotIn("paired changes",judge.reverb_cost(out)[1])
        for w in base["windows"]:
            w["tree_before"]["strataKarplus"]=6
        self.assertNotIn("paired changes",judge.reverb_cost(base)[1])

    def test_a_timed_out_pool_fetch_keeps_recovery_after_the_initial_resume(self):
        from unittest.mock import Mock,patch
        rig=Mock()
        rig.quiet.return_value=([],[])
        provisional={"resume_ack":True,"groups_resumed":True}
        with patch.object(section16,"identify",return_value={"tier":"high","board":"Raspberry Pi 4"}), \
                patch.object(section16,"save_case_state",return_value="/private"), patch.object(section16,"quiet_case"), \
                patch.object(section16,"restore_case_state"), patch.object(section16,"remove_case_files") as remove:
            for flags in ({},{"done":False,"final_resume_ack":True},{"done":True,"final_resume_ack":False}):
                def measure(_,folder,out):
                    out["pool_observation"]=dict(provisional,**flags)
                section16.run_case(rig,"16.4","reverb-cost","high",measure,judge.reverb_cost)
                self.assertIs(rig.save_json.call_args.args[-1]["restored"],False)
                remove.assert_not_called()

    def test_saved_state_is_restored_after_a_failed_measurement_and_kept_if_restore_fails(self):
        from unittest.mock import patch
        class Rig:
            def __init__(self):
                self.rows = []
            def listen(self, *args): pass
            def quiet(self, out):
                out["console_coverage"] = observed_consoles()
                return [], []
            def save_json(self, section, name, out): self.out = out
            def verdict(self, *args, **kw): self.rows.append(args)
        for restore_error in (False, True):
            rig = Rig()
            with patch.object(section16, "identify", return_value={"tier":"high", "board":"Pi 4"}), \
                    patch.object(section16, "save_case_state", return_value="/private"), \
                    patch.object(section16, "quiet_case"), \
                    patch.object(section16, "restore_case_state", side_effect=RuntimeError("restore failed") if restore_error else None) as restore, \
                    patch.object(section16, "remove_case_files") as remove:
                def broken(*args): raise RuntimeError("measurement interrupted")
                section16.run_case(rig, "16.3", "transitions", "high", broken, judge.reverb_transitions)
                restore.assert_called_once_with(rig, "/private")
                self.assertEqual(remove.called, not restore_error)
                self.assertEqual(rig.out["restored"], not restore_error)
                self.assertIn("measurement interrupted", rig.out["error"])

    def test_parse_server_tree_rejects_incomplete_groups_and_counts_real_synths(self):
        self.assertEqual(section16.tree_counts("rig-tree /g_queryTree.reply 0 0 2 7 1 101 -1 strataKarplus 102 -1 strataVoiceMix"),
                         {"strataKarplus":1, "strataVoiceMix":1})
        self.assertIsNone(section16.tree_counts("rig-tree /g_queryTree.reply 0 0 2 7 1 101 -1 strataKarplus"))
        self.assertIsNone(section16.tree_counts("rig-tree /g_queryTree.reply 1 0 0"))

    def test_only_the_scoped_running_tree_can_establish_the_pool_overlap(self):
        names = ["strataKarplus"]*14 + ["strataGrainBuf"]*7 + ["strataGrainRing"]*14 + [
            "strataRingWriteSpectral"]*7 + ["strataEnvelope"]*16 + ["strataScatter"] + [
            "strataVoiceMix"]*7 + ["strataReverbFDN"] + ["strataFastLfoDrunk"]*6 + ["strataDelay"] + ["strataOutRingWrite"]*7
        def raw(root, defs):
            return "/g_queryTree.reply 0 %d %d %s" % (root,len(defs),
                " ".join("%d -1 %s" % (200+i,name) for i,name in enumerate(defs)))
        watch = {"root":31,"held":raw(31,names),"running":raw(31,names),"pause_ack":True,
                 "resume_ack":True,"groups_resumed":True,"done":True,"final_resume_ack":True,
                 "switch_confirmed":True,"switch_times":[7,7.2]}
        out = {"tier":"high","board":"Raspberry Pi 4","windows":[],"pool_observation":watch,
             "pool_state":self.reading(1),"shimmers":[1,1],"scatter_channels":35,"rt_pool_kb":8192}
        self.assertIn("simultaneous allocation graph observed",judge.reverb_cost(out)[1])
        for field,value in (("pool_state",self.reading(0)),("shimmers",[0,1]),("rt_pool_kb",None),("scatter_channels",7)):
            self.assertNotIn("simultaneous allocation graph observed",judge.reverb_cost(dict(out,**{field:value}))[1])
        for changes in ({"running":raw(31,names[1:])},{"running":raw(1,names)},{"running":raw(31,names+["strataKarplus"])},{"groups_resumed":False},
                        {"resume_ack":False},{"done":False},{"final_resume_ack":False},{"switch_confirmed":False},{"switch_times":[7,7.53]},{"running":watch["running"]+" 333 -1 extra"}):
            with self.subTest(changes=list(changes)):
                self.assertNotIn("simultaneous allocation graph observed",
                                 judge.reverb_cost(dict(out,pool_observation=dict(watch,**changes)))[1])

    def test_pool_overlap_must_be_present_in_one_actual_reply(self):
        out = {"tier":"high", "board":"Raspberry Pi 4", "restored":True, "faults":[], "rt_pool_kb":8192,
               "pool_state":self.reading(1), "shimmers":[1,1], "scatter_channels":35}
        nodes = dict(zip(section16.POOL_NODES, (14,7,14,7,16,1,7,1,6,1,7)))
        half = dict(nodes, strataEnvelope=0)
        out["pool_trees"] = [half,dict(nodes,strataKarplus=0)]
        self.assertIn("overlap incomplete", judge.reverb_cost(out)[1])
        out["pool_trees"].append(nodes)
        self.assertIn("legacy", judge.reverb_cost(out)[1])
        self.assertNotIn("simultaneous allocation graph observed", judge.reverb_cost(out)[1])

    def test_wrong_mapped_cc_and_rebounding_tail_are_evidence_of_failure(self):
        out = self.transitions()
        out["feedback"] = {"observed": True, "values":[0,127]}
        self.assertEqual(judge.reverb_transitions(out)[0], judge.FAILED)
        del out["feedback"]
        out["toggles"]["after"]={"seconds":2,"peak_db":-5}
        self.assertEqual(judge.reverb_transitions(out)[0], judge.FAILED)

    def test_cpu_cases_require_one_process_and_all_server_allocations(self):
        out = {"tier":"high", "board":"Raspberry Pi 4", "restored":True, "faults":[],
               "windows":[self.cpu_case(i) for i in (0,1,1,0,0,1)]}
        for sample in out["windows"][-1]["samples"]:
            sample["scsynth_pid"] = "99"
        self.assertIn("process changed between", judge.reverb_cost(out)[1])
        out["faults"] = [["sclang", "server failure", "FAILURE IN SERVER /s_new Group [probe saw #1386]"]]
        self.assertEqual(judge.reverb_cost(out)[0], judge.FAILED)

    def test_standard_return_rejects_equal_rms_dc_and_old_total_rms(self):
        import math
        from unittest.mock import Mock, patch
        sr = 1000
        genuine = [.2*math.sin(2*math.pi*50*i/sr) for i in range(2*sr)]
        same_total_rms = [.2/math.sqrt(2)]*len(genuine)
        with patch.object(section16,"finish_channels",return_value=(sr,[genuine,same_total_rms],{})):
            pair = section16.case_levels(Mock(),"same-rms")
        self.assertAlmostEqual(pair[0], -16.99, places=2)
        self.assertLess(pair[1], judge.LATE_SILENT_DB)
        before = [pair[0],pair[0]]
        levels = {"off":[-100,-100],"before":before,"param":pair,"alt":before}
        out = {"tier":"standard","board":"Raspberry Pi Compute Module 3","return_ac_db":levels}
        self.assertEqual(judge.reverb_standard(out)[0],judge.FAILED)
        del out["return_ac_db"]
        out["return_db"] = dict(levels,param=before)
        self.assertIn("return param unread",judge.reverb_standard(out)[1])
        out["return_db"]["param"] = [-100,-100]
        self.assertEqual(judge.reverb_standard(out)[0],judge.FAILED)

    def test_chatter_after_matron_done_and_before_engine_release_fails(self):
        matron = ["1 rig16-begin t","2.800 rig16-end t"]
        sclang = [".9 rig16-watch t","2.801 reverb freeze toggled","2.900 rig16-engine-released t"]
        observed = section16.toggle_console(matron,sclang,"t")
        self.assertTrue(observed["complete"])
        self.assertEqual(observed["unexpected_count"],1)
        self.assertEqual(observed["engine_end"],2.9)
        out = self.transitions()
        out["toggles"]["console"] = observed
        self.assertEqual(judge.reverb_transitions(out)[0],judge.FAILED)
        # The earlier socket marker did not confirm the final engine toggle.
        self.assertFalse(section16.toggle_console(matron,[sclang[0],"2.9 rig16-done t"],"t")["complete"])
        out["toggles"]["console"] = {"complete":True,"start":1,"end":2.8,"unexpected_count":0}
        self.assertIn("marked maiden output incomplete",judge.reverb_transitions(out)[1])

    def test_sclang_chatter_starts_at_matron_action_and_ends_at_engine_release(self):
        token = "t"
        matron = ["1 rig16-begin t","2.800 rig16-end t"]
        for instant, count in ((.950,0),(1.010,1),(2.801,1),(2.901,0)):
            events = sorted(["0.900 rig16-watch t","2.900 rig16-engine-released t",
                             "%.3f unsolicited message" % instant])
            result = section16.toggle_console(matron,events,token)
            self.assertTrue(result["complete"])
            self.assertEqual(result["unexpected_count"], count, instant)
            # Earlier captures counted the sclang arming period too. Their
            # individually timestamped lines can be judged again offline.
            result.update(unexpected_count=1, unexpected=[["sclang",instant,"unsolicited message"]])
            out = self.transitions()
            out["toggles"]["console"] = result
            self.assertEqual(judge.reverb_transitions(out)[0], judge.FAILED if count else judge.NOT_YET)
        out["toggles"]["console"].update(unexpected_count=40)
        self.assertIn("omitted",judge.reverb_transitions(out)[1])

    def test_xruns_survive_incomplete_cpu_samples(self):
        out = {"tier":"high", "board":"Raspberry Pi 4", "restored":True, "faults":[],
               "windows":[self.cpu_case(i) for i in (0,1,1,0,0,1)]}
        out["windows"][1]["samples"][4]["xruns"] = 5
        del out["windows"][1]["samples"][-1]["jack_cpu"]
        verdict, what = judge.reverb_cost(out)
        self.assertEqual(verdict, judge.FAILED)
        self.assertIn("5 xruns", what)
        self.assertIn("samples", what)

    def test_zero_or_changed_standard_audio_fails_on_the_measured_board(self):
        def result(board, audio):
            out = {"board":board, "tier":"standard", "return_ac_db":audio, "restored":True, "faults":[]}
            return judge.reverb_standard(out)
        full = {"off":[-100,-100], "before":[-25,-26], "param":[-25,-26], "alt":[-25,-26]}
        for board in ("Raspberry Pi Compute Module 3 Plus","Raspberry Pi 4 Model B"):
            self.assertEqual(result(board, full)[0], judge.NOT_YET)
            self.assertIn("return", result(board,{})[1])
            for target in ("before","param","alt"):
                v, what = result(board, dict(full, **{target:[-25,-100]}))
                self.assertEqual(v, judge.FAILED)
                self.assertEqual(what.startswith(judge.UNDER_PROXY), "Pi 4" in board)
            self.assertEqual(result(board, dict(full,off=[-25,-100]))[0], judge.FAILED)

    def test_standard_records_one_uninterrupted_source_around_both_real_requests(self):
        from unittest.mock import Mock, patch
        rig, order = Mock(), []
        rig.device.lua_value.return_value = '{"selected":["reverb","freeze"],"row":["freeze","--"]}'
        def audio(_rig,name):
            order.append(name)
            return [-25,-25]
        with patch.object(section16, "start_case_audio"), patch.object(section16, "sets"), \
                patch.object(section16.time, "sleep"), patch.object(section16, "play") as play, \
                patch.object(section16, "case_levels", side_effect=audio), \
                patch.object(section16, "freeze_reading",return_value=self.reading(0)), \
                patch.object(section16, "feedback_action",side_effect=lambda *_: order.append("request")), \
                patch.object(section16, "lua_action",side_effect=lambda _,script: order.append("ALT") if "alt_press" in script else None):
            out = {}
            section16.measure_standard(rig, "/private", out)
            play.assert_called_once_with(rig, 1)
            self.assertEqual(order, ["rs-off","rs-before","request","rs-param","ALT","rs-alt"])
            self.assertEqual(set(out["return_ac_db"]), {"off","before","param","alt"})

    def test_proxy_failure_uses_results_classifier(self):
        out = {"tier":"standard", "board":"Raspberry Pi 4 Model B", "param": self.reading(1)}
        v, what = judge.reverb_standard(out)
        self.assertEqual(v, judge.FAILED)
        self.assertTrue(what.startswith(judge.UNDER_PROXY))
        self.assertFalse(judge.reverb_standard(dict(out,board="Raspberry Pi Compute Module 3"))[1].startswith(judge.UNDER_PROXY))

    def test_toggle_clock_is_quiet_and_numeric_script_output_reaches_the_verdict(self):
        import subprocess
        from unittest.mock import Mock

        device = norns.Device("offline.invalid")
        device.repl = Mock(side_effect=lambda port, lang, text, wait, until: text)
        wire = device.lua(section16.TOGGLES.replace("TOKEN", "trial"))
        script = """
arg[0] = "test/toggle_test.lua"
package.path = "test/?.lua;" .. package.path
local h = require("helpers")
h.finish_startup(h.load_strata())
local rig = dofile("test/device/driver.lua")
local start = util.time()
print = function(value) h.real_print(string.format("%.3f %s", util.time()-start, tostring(value))) end
if chatter then
  local stop = rig.stop_all
  rig.stop_all = function() print(907); stop() end
end
-- Matron prints returned values before the new clock wakes from its first sleep.
local compile = loadstring or load
load = compile
local wire = WIRE
local chunk = compile("return "..wire..";") or assert(compile(wire))
local result = chunk()
if result ~= nil then print(result) end
clock.run_for(2)
h.remove_tree(h.data_root)
"""
        script = script.replace("WIRE", norns.repl.lua_string(wire.encode()))
        observer = ["-0.1 rig16-watch trial", "2.1 rig16-engine-released trial"]
        runners = [runner for runner in ("lua", "luajit") if shutil.which(runner)]
        self.assertTrue(runners, "the toggle REPL regression needs Lua")
        for runner in runners:
            for chatter, expected in (("false", []), ("true", ["907"])):
                with self.subTest(runner=runner, chatter=chatter):
                    run = subprocess.run([runner, "-"], input="chatter="+chatter+"\n"+script,
                                         cwd=os.path.join(HERE, "..", ".."), text=True, capture_output=True,
                                         env=screens.lua_environment(), timeout=30, check=True)
                    observed = section16.toggle_console(run.stdout.splitlines(), observer, "trial")
                    self.assertTrue(observed["complete"], run.stdout)
                    self.assertAlmostEqual(observed["end"]-observed["start"], 1.8, delta=.02)
                    self.assertEqual([line for _, _, line in observed["unexpected"]], expected)
                    case = self.transitions()
                    case["toggles"]["console"] = observed
                    self.assertEqual(judge.reverb_transitions(case)[0], judge.FAILED if expected else judge.NOT_YET)

    def test_marked_console_chatter_and_gaps_are_independent(self):
        token = "9421ace"
        lua = ["1 rig16-begin "+token,"1.01 <ok>","1.02 ","3 rig16-end "+token]
        sc = ["0.9 rig16-watch "+token, "3.1 rig16-engine-released "+token]
        def observe(matron, sclang):
            return section16.toggle_console(matron,sclang,token)
        clean = observe(lua,sc)
        self.assertTrue(clean["complete"])
        self.assertEqual(clean["unexpected"], [])
        for matron,sclang in ((lua[:2]+["2 reverb freeze toggled"]+lua[2:],sc),
                              (lua,sc[:1]+["2 reverb freeze toggled"]+sc[1:])):
            observed = observe(matron,sclang)
            self.assertIn("reverb freeze toggled", str(observed["unexpected"]))
            out = self.transitions()
            out["toggles"]["console"] = observed
            self.assertEqual(judge.reverb_transitions(out)[0], judge.FAILED)
        for matron,sclang in ((lua[1:],sc),(lua,sc[1:]),(lua[:2]+["2 rig-console: lost connection"]+lua[2:],sc),
                              (lua,sc[:1]+["2 rig-console: listening to port"]+sc[1:])):
            self.assertFalse(observe(matron,sclang)["complete"])

    def toggle_drive_reading(self, playing):
        return {"running": "1000000" if playing else "0000000", "source": 0, "extra": 0,
                "voice": ["strataSaw", 1, 220] if playing else ["absent"],
                "stage": ["strataVoiceMix", 0, 0, 0, 1], "reverb": ["strataReverbFDN", 1],
                "delay": ["strataDelay", 0]}

    def test_toggle_collection_keeps_separate_recorder_command_and_engine_endpoints(self):
        from unittest.mock import Mock, patch
        class Clock:
            now = 100.
            def monotonic(self): return self.now
            def sleep(self, seconds): self.now += seconds
        clock, rig = Clock(), Mock()
        starts = {}
        broken = None
        def record(seconds, name, **kwargs):
            if name == broken:
                raise OSError("missing recording " + name)
            starts[name] = clock.now
            clock.sleep(.02)
            finish = clock.now + seconds
            def wait(timeout):
                clock.sleep(max(0, finish - clock.now))
                return 0
            return {"name": name, "seconds": seconds, "process": Mock(wait=wait)}
        rig.record_start.side_effect = record
        def finish(_, handle):
            handle["process"].wait(timeout=60)
            frames = handle["seconds"] * 1000
            return 1000, [[.1] * frames] * 2, {"channels": [{"clicks": []}] * 2}
        def lua(code, **kwargs):
            clock.sleep(1.8)
            stop()
            return "rig16-toggles " + json.dumps(self.transitions()["toggles"]["events"])
        rig.device.lua.side_effect = lua
        playing = False
        def play(*args):
            nonlocal playing
            playing = True
        def stop(*args):
            nonlocal playing
            playing = False
        def sc(code, wait, until):
            if until.startswith("rig16-drive-"):
                prefix = until.removesuffix(" done")
                data = self.toggle_drive_reading(playing)
                lines = [prefix + " " + k + " " + (" ".join(map(str, v)) if isinstance(v, list) else str(v))
                         for k, v in data.items()]
                return "\n".join(lines + [until])
            return until
        rig.device.sc.side_effect = sc
        rig.device.sc_value.return_value = ";".join("%s,%d" % tuple(e) for e in self.transitions()["toggles"]["events"])
        queried = []
        def read(_, key, value):
            queried.append((key, clock.now))
            return value
        with patch.multiple(section16, time=clock, play=play, stop=stop, sets=Mock(), read_stage=read,
                            freeze_reading=lambda rig: self.reading(0), finish_channels=finish):
            toggles = section16.toggle_case(rig)
            initial_starts = starts.copy()
            for bad, good in (("reference", "released"), ("released", "reference")):
                with self.subTest(bad=bad):
                    broken = "rt-normal" if bad == "reference" else "rt-toggles"
                    partial = section16.toggle_case(rig)
                    self.assertIn("missing recording", partial[bad + "_capture"]["error"])
                    self.assertEqual(len(partial[good + "_channels"]), 2)
                    self.assertEqual(partial[good + "_capture"]["drive_before"], self.toggle_drive_reading(True))
                    self.assertEqual(partial[good + "_capture"]["drive_after"], self.toggle_drive_reading(False))
            broken = "rt-normal"
            with patch.object(section16, "read_stage", side_effect=lambda rig, key, value: 0 if key == "stopped" else value):
                uncertain = section16.toggle_case(rig)
            self.assertIn("reset", uncertain["reference_capture"])
            self.assertNotIn("released_channels", uncertain)
        for leg, wav, duration in (("released", "rt-toggles", 12), ("reference", "rt-normal", 10)):
            self.assertIn(leg + "_capture", toggles)
            capture = toggles[leg + "_capture"]
            self.assertEqual(capture["wav"], wav + ".wav")
            self.assertEqual(capture["frames"], 1000 * duration)
            self.assertEqual(capture["recorder_s"], [initial_starts[wav], initial_starts[wav] + .02 + duration])
            before, end = capture["recorder_s"]
            self.assertLess(before, capture["action_s"][0])
            self.assertLessEqual(capture["action_s"][1], end)
            self.assertEqual(capture["before"]["playing"], 1)
            self.assertEqual(capture["after"]["stopped"], 1)
            self.assertEqual(capture.get("drive_before"), self.toggle_drive_reading(True))
            self.assertEqual(capture.get("drive_after"), self.toggle_drive_reading(False))
            self.assertEqual(capture["applied"], {"frozen": 0, "stopped": 1})
            self.assertIn(("frozen", end), queried)

    def test_marked_recording_keeps_its_original_bytes_and_archives_them_on_retry_after_failure(self):
        from contextlib import contextmanager
        from unittest.mock import Mock, patch
        from pathlib import Path
        import rig as rig_module

        @contextmanager
        def observed(_, capture):
            capture["frame_clock"] = {}
            yield "timing:frames"

        for phase, error in (("analyze", OSError), ("save", OSError), ("save", KeyboardInterrupt),
                             ("marker", OSError), ("tails", KeyboardInterrupt)):
            with self.subTest(phase=phase, error=error), tempfile.TemporaryDirectory() as tmp:
                folder = Path(tmp)
                remote = folder / "remote.wav"
                wm.write_wav(str(remote), 2000, [[.1]*200, [-.1]*200, [0]*200])
                original = remote.read_bytes()
                rig = rig_module.Rig("offline.invalid", tmp, results_path=str(folder / "RESULTS.md"))
                rig.device.fetch = shutil.copyfile
                rig.device.ssh = lambda _: remote.unlink()
                handle = dict(seconds=10, name="rt-normal", remote=str(remote), process=Mock(), started=0)
                rig.record_start = Mock(return_value=handle)
                target, name = {"analyze": (wm, "analyze"), "save": (rig, "save_json"),
                                "marker": (section16.toggle_frames, "marker_blocks"),
                                "tails": (section16, "stereo_tails")}[phase]
                with patch.dict(os.environ, {"RIG_KEEP_WAVS": ""}), patch.object(target, name, side_effect=error("interrupted")), \
                     patch.multiple(section16, play=Mock(), stop=Mock(), toggle_readbacks=Mock(), toggle_drive=Mock()), \
                     patch.object(section16.time, "sleep"), patch.object(section16.toggle_frames, "observe", observed):
                    with self.assertRaises(error):
                        section16.toggle_tail_take(rig, {}, {"id":"a"*32}, "reference", "rt-normal", 10)
                self.assertFalse(remote.exists())
                fetched = folder / "16" / "rt-normal.wav"
                self.assertTrue(fetched.exists(), phase)
                self.assertEqual(fetched.read_bytes(), original)
                wm.write_wav(str(remote), 2000, [[.2]*200, [-.2]*200, [0]*200])
                replacement = remote.read_bytes()
                rig.record_finish(handle, "16", keep=True, analyze=False)
                kept, = fetched.parent.glob("rt-normal-*.wav")
                self.assertEqual(kept.read_bytes(), original)
                self.assertEqual(fetched.read_bytes(), replacement)

    def test_successful_marked_wavs_follow_retention_policy_only_after_the_case_is_saved(self):
        from contextlib import contextmanager
        from pathlib import Path
        from unittest.mock import Mock, patch
        import rig as rig_module

        for keep, interrupt, fault in (("", False, ""), ("1", False, ""), ("", True, ""),
                                       ("", False, "gap"), ("", False, "short"), ("", False, "exit"),
                                       ("", False, "foreign"), ("", False, "clock reversal")):
            with tempfile.TemporaryDirectory() as tmp, self.subTest(keep=keep, interrupt=interrupt, fault=fault):
                root = Path(tmp)
                rig = rig_module.Rig("offline.invalid", tmp, results_path=str(root / "RESULTS.md"))
                remote = root / "remote.wav"
                current, originals = {}, {}
                @contextmanager
                def observe(_, capture):
                    current["id"] = capture["id"]
                    nodes = [111, 222]
                    capture.update(timing_method="JACK frame marker", server_nodes=nodes, fdn_after=222)
                    capture["frame_clock"] = {"record":{"id":capture["id"], "nodes":nodes, "period":64,
                                                        "rate":2000, "xruns":0, "observations":{}}}
                    if fault == "clock reversal" and capture["wav"] == "rt-normal.wav":
                        capture["frame_clock"]["record"]["observations"]["frozen"] = [
                            [200, 212, 0], [24000, 24012, 1], [300, 312, 0]]
                    yield "timing:frames"
                def start(seconds, name, ports, **kwargs):
                    frames = (2 if fault == "short" and name == "rt-normal" else seconds) * 2000
                    marker = [0.] * frames
                    for i in range(0, frames - 20, 64):
                        if fault == "gap" and name == "rt-normal" and i == 640:
                            continue
                        marker[i:i+21] = [-.75] + [.125 + b/512 for b in bytes.fromhex(current["id"]) + i.to_bytes(4,"big")]
                    wm.write_wav(str(remote), 2000, [[.1]*frames, [-.1]*frames, marker])
                    originals[name] = remote.read_bytes()
                    process = Mock()
                    process.wait.return_value = 9 if fault == "exit" and name == "rt-normal" else 0
                    return dict(seconds=seconds, name=name, remote=str(remote), process=process, started=0)
                rig.record_start = start
                rig.device.fetch = shutil.copyfile
                rig.device.ssh = lambda _: remote.unlink()
                rig.listen, rig.quiet, rig.verdict = Mock(), Mock(return_value=([],[])), Mock()
                save = rig.save_json
                def publish(section, name, data):
                    if name == "reverb-transitions":
                        self.assertEqual(len(originals), 2)
                        for wav, original in originals.items():
                            self.assertEqual((root / "16" / (wav + ".wav")).read_bytes(), original)
                        if interrupt:
                            raise KeyboardInterrupt()
                    save(section, name, data)
                    if fault == "foreign" and name == "reverb-transitions":
                        ref = root / "16/rt-normal.wav"
                        ref.rename(root / "original.wav")
                        ref.write_bytes(b"unrelated recording")
                rig.save_json = publish
                def measure(device, folder, out, completed):
                    out["toggles"] = {}
                    section16.toggle_case(device, out["toggles"], completed)
                with patch.dict(os.environ, {"RIG_KEEP_WAVS":keep}), patch.object(section16.time, "sleep"), \
                     patch.object(section16.toggle_frames, "observe", observe), \
                     patch.multiple(section16, identify=lambda r:{"tier":"high"}, save_case_state=Mock(return_value="temp"),
                                    quiet_case=Mock(), restore_case_state=Mock(), remove_case_files=Mock(), read_toggle_console=Mock(),
                                    measure_transitions=measure, play=Mock(), stop=Mock(), run_toggle_sequence=Mock(),
                                    toggle_readbacks=Mock(return_value={}), toggle_drive=Mock(return_value={})):
                    if interrupt:
                        with self.assertRaises(KeyboardInterrupt):
                            section16.reverb_transitions(rig)
                    else:
                        self.assertEqual(section16.reverb_transitions(rig), 0)
                for wav, original in originals.items():
                    path = root / "16" / (wav + ".wav")
                    if fault == "foreign" and wav == "rt-normal":
                        self.assertEqual(path.read_bytes(), b"unrelated recording")
                    elif keep or interrupt or (fault and wav == "rt-normal"):
                        self.assertEqual(path.read_bytes(), original)
                    else:
                        self.assertFalse(path.exists())

    def test_toggle_comparison_places_each_tail_and_distinguishes_a_late_sustained_return(self):
        import copy
        import rejudge
        rate = 2000
        def channel(seconds, start, sustained):
            levels = [0.] * (seconds * 100)
            for i in range(start, len(levels)):
                levels[i] = max(-50., -(i - start))
            for i in range(start + 55, start + 55 + (50 if sustained else 1)):
                levels[i] = -34
            return [.1 * 10 ** (db / 20) * (-1) ** n for db in levels for n in range(20)]

        out = self.transitions()
        toggles = out["toggles"]
        toggles["console_token"] = "cafebabecafebabe"
        for name, file, seconds, start in (("released", "rt-toggles", 12, 500), ("reference", "rt-normal", 10, 400)):
            settings = {"frozen": 0, "size": .8, "damp": .5, "shimmer": 0}
            toggles[name + "_capture"] = {"id": file + "-take", "case": toggles["console_token"],
                "wav": file + ".wav", "rate": rate, "frames": seconds * rate,
                "recorder_s": [10, 10 + seconds + .1], "returncode": 0,
                "action_s": [10 + start/100 - .2, 10 + start/100],
                "applied": {"stopped": 1, "frozen": 0}, "before": dict(settings, playing=1),
                "after": dict(settings, stopped=1), "drive_before": self.toggle_drive_reading(True),
                "drive_after": self.toggle_drive_reading(False)}
            clean = channel(seconds, start, False)
            right = channel(seconds, start, name == "released")
            readings = section16.stereo_tails([clean, right], rate)
            toggles[name + "_channels"] = [dict(row, capture=file + "-take", channel=i) for i, row in enumerate(readings)]

        judge_run = next(rule for item, _, rule in rejudge.ENTRIES if item == "16.3")
        verdict, detail = judge_run(None, json.loads(json.dumps(out)))
        self.assertEqual(verdict, judge.FAILED)
        self.assertIn("matched right", detail)
        self.assertIn("+49 windows", detail)
        self.assertIn("longest 0.500 s", detail)
        self.assertIn("longest 0.010 s", detail)
        self.assertIn("-54.00 dBFS", detail)
        self.assertIn("WAV fall", detail)
        self.assertIn("common", detail)
        for leg in ("released", "reference"):
            for key, value in (("before", {}), ("after", {"stopped": 0}), ("action_s", [12, 18]),
                               ("recorder_s", [10, 18]), ("returncode", 1), ("applied", {}),
                               ("frames", 8000), ("wav", "other.wav"), ("case", "another-take")):
                broken = copy.deepcopy(out)
                broken["toggles"][leg + "_capture"][key] = value
                verdict, detail = judge_run(None, broken)
                self.assertEqual(verdict, judge.FAILED, (leg, key))
                self.assertNotIn("matched right", detail, (leg, key))
                self.assertIn("longest 0.500 s", detail)
            for where, field, value in (("drive_before", "source", 1), ("drive_before", "running", "1100000"),
                                        ("drive_before", "extra", 1), ("drive_after", "running", "0000001"),
                                        ("drive_before", "voice", ["strataFM", 1, 220]),
                                        ("drive_before", "voice", ["strataSaw", 1, 440]),
                                        ("drive_before", "stage", ["strataVoiceMix", 0, .5, 0, 1]),
                                        ("drive_before", "stage", ["strataVoiceMix", 0, 0, .5, 1])):
                broken = copy.deepcopy(out)
                broken["toggles"][leg + "_capture"][where][field] = value
                with self.subTest(leg=leg, field=field, value=value):
                    self.assertNotIn("matched right", judge_run(None, broken)[1])
            duplicate = copy.deepcopy(out)
            receipt = duplicate["toggles"][leg + "_capture"]
            other = "reference" if leg == "released" else "released"
            receipt["id"] = duplicate["toggles"][other + "_capture"]["id"]
            for row in duplicate["toggles"][leg + "_channels"]:
                row["capture"] = receipt["id"]
            with self.subTest(duplicate=leg):
                self.assertNotIn("matched right", judge_run(None, duplicate)[1])
            short = copy.deepcopy(out)
            receipt = short["toggles"][leg + "_capture"]
            receipt["frames"] -= rate // 10
            for row in short["toggles"][leg + "_channels"]:
                row["seconds"] = receipt["frames"] / rate
                del row["after"]["trace"]["levels_dbfs"][-10:]
                row["after"]["seconds"] -= .1
            with self.subTest(short=leg):
                self.assertNotIn("matched right", judge_run(None, short)[1])
            for edge in (0, -1):
                broken = copy.deepcopy(out)
                broken["toggles"][leg + "_channels"][1]["after"]["trace"]["levels_dbfs"].pop(edge)
                self.assertNotIn("matched right", judge_run(None, broken)[1])
        del toggles["reference_capture"], toggles["released_capture"]
        verdict, detail = judge_run(None, out)
        self.assertEqual(verdict, judge.FAILED)
        self.assertNotIn("matched right", detail)
        self.assertIn("comparison unverified", detail)
        self.assertIn("reference right", detail)
        self.assertIn("longest 0.500 s", detail)

    def test_a_stuck_right_return_is_detected_in_stereo_wav_and_legacy_summaries_are_partial(self):
        import math
        sr = 2000
        tone = [0.2*math.sin(2*math.pi*200*i/sr) for i in range(10*sr)]
        decays = [v * 10 ** (-max(i/sr-3,0) * 2) for i,v in enumerate(tone)]
        import tempfile
        def recorded(right):
            with tempfile.NamedTemporaryFile(suffix=".wav") as take:
                wm.write_wav(take.name, sr, [decays,right])
                rate,channels = wm.read_wav(take.name)
            return section16.stereo_tails(channels,rate)
        clean, actual = recorded(decays), recorded(tone)
        self.assertGreater(clean[1]["tail_s"],0)
        out = self.transitions()
        out["toggles"].update(released_channels=actual, reference_channels=clean)
        self.assertEqual(judge.reverb_transitions(out)[0], judge.FAILED)
        out["toggles"].update(released_channels=clean, reference_channels=actual)
        self.assertNotIn("stereo decay verified",judge.reverb_transitions(out)[1])
        out["toggles"].update(released_channels=clean, reference_channels=clean)
        self.assertIn("stereo decay verified",judge.reverb_transitions(out)[1])
        del out["toggles"]["released_channels"]
        self.assertIn("stereo",judge.reverb_transitions(out)[1])

    def test_snapshot_checks_transient_state_before_the_pset_writes(self):
        from unittest.mock import Mock, patch
        rig = Mock()
        rig.device.ssh.return_value = "/private"
        def reject_active_recording(_rig, body):
            if "S.lib.record.state" in body and "S.lib.notes.slots" in body:
                self.assertLess(body.index("S.lib.record.state"), body.index("params:write"))
                raise RuntimeError("in-flight capture")
        with patch.object(section16, "case_files"), patch.object(section16, "remove_case_files"), \
                patch.object(section16, "lua_action", side_effect=reject_active_recording):
            with self.assertRaisesRegex(RuntimeError, "in-flight capture"):
                section16.save_case_state(rig)

    def test_drift_cannot_tick_between_snapshot_and_pset_or_between_restore_and_readback(self):
        from unittest.mock import Mock, patch
        rig = Mock()
        rig.device.ssh.return_value = "/private"
        actions = []
        with patch.object(section16, "lua_action", side_effect=lambda _,body: actions.append(body)), \
                patch.object(section16, "case_files"), patch.object(time, "sleep"):
            section16.save_case_state(rig)
            self.assertTrue(any('write(folder.."/state.data",m)' in a and 'params:write' in a for a in actions))
            actions.clear()
            section16.restore_case_state(rig, "/private")
            self.assertTrue(any('params:read' in a and 'params:write' in a and 'script state changed' in a for a in actions))

    def test_partial_restoration_keeps_the_disk_backup_independent(self):
        from unittest.mock import patch
        with patch.object(section16, "lua_action", side_effect=RuntimeError("unreadable original PSET")), \
                patch.object(section16, "case_files") as files:
            with self.assertRaises(RuntimeError):
                section16.restore_case_state(object(), "/private")
            files.assert_called_once_with(unittest.mock.ANY, "/private", "restore")

    def test_new_steps_are_registered_live_and_offline(self):
        import rejudge
        for i, name in enumerate(("reverb_transitions", "reverb_cost", "reverb_standard"), 3):
            with self.subTest(name=name):
                self.assertIn(name, sections.STEPS)
                self.assertIn(name, sections.LEAVE_PLAYING)  # snapshot the active voices before stopping them
                self.assertTrue(any(row[:2] == ("16.%d" % i, "16/"+name.replace("_","-")+".json")
                                    for row in rejudge.ENTRIES))

    def test_different_workloads_are_not_reported_as_a_matched_cpu_comparison(self):
        out = {"tier":"high", "board":"Raspberry Pi 4", "restored":True, "faults":[],
               "windows":[self.cpu_case(i) for i in (0,1,1,0,0,1)]}
        out["windows"][2]["tree_before"] = dict(out["windows"][2]["tree_before"], strataEnvelope=12)
        what = judge.reverb_cost(out)[1]
        self.assertIn("workload differed", what)
        self.assertNotIn("paired changes", what)

    def test_side_file_restore_includes_numbered_backups_and_preserves_unrelated_files(self):
        import pathlib, subprocess, sys, tempfile
        with tempfile.TemporaryDirectory() as base:
            data = pathlib.Path(base, "data")
            data.mkdir()
            keep = pathlib.Path(base, "keep")
            keep.mkdir()
            backup = data / "scenes.data.bak.2"
            backup.write_bytes(b"before")
            def action(mode):
                subprocess.run([sys.executable, "-c", section16.CASE_FILES, data, keep, mode], check=True)
            action("save")
            backup.write_bytes(b"after")
            (data / "matrix.data.bak.3").touch()
            (data / "unrelated.data").touch()
            action("restore")
            self.assertEqual(backup.read_bytes(), b"before")
            self.assertFalse((data / "matrix.data.bak.3").exists())
            self.assertTrue((data / "unrelated.data").exists())

    def test_standard_needs_the_correct_selected_row_and_refused_state(self):
        out = {"board": "Raspberry Pi Compute Module 3 Plus", "tier": "standard", "before": self.reading(0),
               "param": self.reading(0), "after_alt": self.reading(0), "row": ["freeze", "--"],
               "selected": ["reverb","freeze"], "restored": True, "faults": []}
        v,text = judge.reverb_standard(out)
        self.assertEqual(v, judge.NOT_YET)
        self.assertIn("controller", text)
        self.assertIn("3.8", text)
        for change in ({"param": self.reading(1)}, {"row": ["freeze", "on"]}, {"after_alt": self.reading(1)}):
            self.assertEqual(judge.reverb_standard(dict(out, **change))[0], judge.FAILED)
        for change in ({"selected": ["delay","freeze"]}, {"row": []}, {"restored": None}):
            self.assertEqual(judge.reverb_standard(dict(out, **change))[0], judge.NOT_YET)
        self.assertIn("proxy", judge.reverb_standard(dict(out, board="Raspberry Pi 4 Model B"))[1])
        self.assertEqual(judge.reverb_standard({})[0], judge.NOT_YET)


class Honesty(unittest.TestCase):
    """Evidence kept run by run, and every threshold change logged (review finding 11)."""

    def test_saving_evidence_again_keeps_the_earlier_run_under_a_stamped_name(self):
        import rig as rigmod
        with tempfile.TemporaryDirectory() as folder:
            r = rigmod.Rig("device.invalid", folder, results_path=os.path.join(folder, "R.md"))
            first = r.save_json("4", "freeze-hold", {"run": 1})
            os.utime(first, (1764670000, 1764670000))
            r.save_json("4", "freeze-hold", {"run": 2})
            names = sorted(os.listdir(os.path.join(folder, "4")))
            self.assertEqual(len(names), 2, names)
            self.assertIn("freeze-hold.json", names)
            kept = [n for n in names if n != "freeze-hold.json"][0]
            self.assertRegex(kept, r"^freeze-hold-\d{8}-\d{6}\.json$")
            with open(os.path.join(folder, "4", kept), encoding="utf-8") as handle:
                self.assertEqual(json.load(handle), {"run": 1})
            self.assertEqual(r.read_json(os.path.join("4", "freeze-hold.json"), None), {"run": 2})

    def test_every_evidence_write_goes_through_new_evidence(self):
        # every file the rig writes on the workstation takes its path from rig.new_evidence (or Rig.evidence_path),
        # which moves an earlier run's file of that name aside first, and write_json_atomic takes only the
        # bookkeeping names (EVIDENCE_BOOKKEEPING); what this cannot see: device.sh's and subprocesses' own writes
        # (render_pages.py's PNG, replay.lua), a redirection in a command run on the device, and a path made new
        # once and written twice
        self.assertEqual(evidence_write_problems(), [])

    def test_the_evidence_write_check_finds_a_write_by_name(self):
        source = ("def step(rig):\n"
                  "    with open(os.path.join(rig.folder('6'), 'soak-samples.json'), 'w') as handle:\n"
                  "        handle.write('x')\n"
                  "    rig.device.fetch('a', os.path.join(rig.out, 'b.wav'))\n"
                  "    path = rig.evidence_path('6', 'c.json')\n"
                  "    with open(path, 'w') as handle:\n"
                  "        handle.write('x')\n"
                  "    with open(os.path.join(path, 'inside'), 'w') as handle:\n"
                  "        handle.write('x')\n")
        problems = evidence_write_problems({"fake.py": source})
        self.assertEqual(len(problems), 2, problems)
        self.assertTrue(problems[0].startswith("fake.py:2"), problems)
        self.assertTrue(problems[1].startswith("fake.py:4"), problems)
        # the other ways a file is written: an evidence name through write_json_atomic (only the bookkeeping
        # files may go there), Path.write_text and write_bytes, and a move into place
        source = ("ORIGINAL = 'tier-original.json'\n"
                  "def step(rig):\n"
                  "    rig.write_json_atomic('17/each-set-pi4.json', {})\n"
                  "    rig.write_json_atomic('verdicts.json', {})\n"
                  "    rig.write_json_atomic(ORIGINAL, {})\n"
                  "    pathlib.Path(rig.out, 'x.txt').write_text('x')\n"
                  "    pathlib.Path(rig.out, 'y.bin').write_bytes(b'x')\n"
                  "    os.replace('/tmp/a', os.path.join(rig.out, 'z.json'))\n"
                  "    shutil.move('/tmp/a', os.path.join(rig.out, 'w.json'))\n"
                  "    os.rename('/tmp/a', rig.evidence_path('6', 'v.json'))\n")
        problems = evidence_write_problems({"fake.py": source})
        self.assertEqual([p.split()[0] for p in problems], ["fake.py:3", "fake.py:6", "fake.py:7", "fake.py:8",
                                                             "fake.py:9"], problems)

    def test_new_evidence_keeps_an_earlier_file_and_returns_the_path(self):
        import rig as rigmod
        with tempfile.TemporaryDirectory() as folder:
            r = rigmod.Rig("device.invalid", folder, results_path=os.path.join(folder, "R.md"))
            first = r.write_evidence("17", "kept.txt", "one\n")
            os.utime(first, (1764670000, 1764670000))
            self.assertEqual(r.write_evidence("17", "kept.txt", "two\n"), first)
            names = sorted(os.listdir(os.path.join(folder, "17")))
            self.assertEqual(len(names), 2, names)
            with open(first, encoding="utf-8") as handle:
                self.assertEqual(handle.read(), "two\n")

    def test_every_threshold_is_its_pinned_value_or_its_last_logged_change(self):
        problems = rule_log_problems(all_thresholds(), pinned_thresholds(), read_rule_log())
        self.assertEqual(problems, [])

    def test_the_commits_a_fix_is_judged_at_are_a_rule_too(self):
        # a commit added to the list a fix's runs must hold changes what counts: logged like a threshold
        self.assertEqual(all_thresholds()["FIX_1388_COMMITS"], list(judge.FIX_1388_COMMITS))
        current = dict(all_thresholds(), FIX_1388_COMMITS=list(judge.FIX_1388_COMMITS) + ["2bb38fc4"])
        self.assertTrue(rule_log_problems(current, pinned_thresholds(), read_rule_log()))

    def test_a_measure_s_constant_changed_without_a_log_entry_fails(self):
        # wavmeasure's and consoles' constants and numeric defaults are rules too (the click and dropout floors,
        # the 12x ratio, the recorder's window); what this cannot see: a number written inside a function's body
        for name in ("wavmeasure.clicks.ratio", "wavmeasure.CLICK_MIN_FLOOR", "wavmeasure.RELATIVE_FLOOR_DB",
                     "wavmeasure.dropouts.floor_db", "consoles.RECORDER_EDGE_S"):
            self.assertIn(name, all_thresholds())
            current = dict(all_thresholds(), **{name: 123.0})
            problems = rule_log_problems(current, pinned_thresholds(), read_rule_log())
            self.assertTrue(any(name in p for p in problems), (name, problems))

    def test_a_threshold_changed_without_a_log_entry_fails(self):
        current = dict(all_thresholds(), BUZZ_DB=-25.0)
        problems = rule_log_problems(current, pinned_thresholds(), read_rule_log())
        self.assertTrue(any("BUZZ_DB" in p for p in problems), problems)
        # logged, with the old value it replaced, it passes
        log = read_rule_log() + [{"rule": "BUZZ_DB", "old": judge_thresholds()["BUZZ_DB"], "new": -25.0,
                                  "reason": "x", "proof": "y"}]
        self.assertEqual(rule_log_problems(current, pinned_thresholds(), log), [])
        # an entry whose old value is not the one before it breaks the chain
        bad = read_rule_log() + [{"rule": "BUZZ_DB", "old": -1.0, "new": -25.0, "reason": "x", "proof": "y"}]
        self.assertTrue(rule_log_problems(current, pinned_thresholds(), bad))
        # an entry without its reason or its proof rerun is refused
        bare = read_rule_log() + [{"rule": "BUZZ_DB", "old": judge_thresholds()["BUZZ_DB"], "new": -25.0,
                                   "reason": "", "proof": ""}]
        self.assertTrue(rule_log_problems(current, pinned_thresholds(), bare))

    def test_plain_replay_carries_observations_only_from_that_capture(self):
        import rejudge
        import rig as rigmod
        name = "8/setup-slot-length.json"
        data = Section8().setup_evidence()
        for commit in ("first", "second"):
            with self.subTest(commit=commit), tempfile.TemporaryDirectory() as folder:
                rig = rigmod.Rig("offline.invalid", folder)
                run = {"commit": "first", "date": "2026-12-03 12:00"}
                rig.save_json("8", "setup-slot-length", data, run=run)
                rig.counting = lambda: {"lua_sent": 10, "sclang_received": 9}
                rig.engine_broken = ("missing mix", "3/probe-A.txt")
                rig.verdict("8.11", *judge.setup_slot_length(data), name)
                replay = rigmod.Rig("offline.invalid", folder)
                rejudge.rejudge(replay, only=["8.11"])
                saved = replay.read_json("verdicts.json", {})["8.11"]
                self.assertEqual((saved["counts"], saved["engine_broken"]), (rig.counting(), list(rig.engine_broken)))
                rig.save_json("8", "setup-slot-length", data, run=dict(run, commit=commit))
                rejudge.rejudge(replay, only=["8.11"])
                new = replay.read_json("verdicts.json", {})["8.11"]
                self.assertEqual(new["verdict"], "PASSED")
                self.assertNotIn("counts", new)
                self.assertNotIn("engine_broken", new)

    def test_live_probe_is_saved_beside_an_independent_failure_or_unmeasured_reading(self):
        import rejudge
        import rig as rigmod
        for own in (judge.NOT_YET, judge.FAILED):
            with self.subTest(own=own), tempfile.TemporaryDirectory() as folder:
                rig = rigmod.Rig("offline.invalid", folder)
                path = "8/setup-slot-length.json"
                rig.save_json("8", "setup-slot-length", Section8().setup_evidence())
                rig.engine_broken = ("mix missing", "8/probe.txt")
                rig.verdict("8.11", own, "original measurement", path)
                before = rig.read_json("verdicts.json", {})["8.11"]
                self.assertEqual((before["verdict"], before.get("engine_broken")), (own, list(rig.engine_broken)))
                rejudge.rejudge(rigmod.Rig("offline.invalid", folder), only=["8.11"])
                after = rig.read_json("verdicts.json", {})["8.11"]
                self.assertEqual((after["verdict"], after.get("engine_broken")), (judge.FAILED, list(rig.engine_broken)))

    def test_soak_replay_matches_the_graph_to_its_original_inputs(self):
        import hashlib
        import rejudge
        from pathlib import Path
        from rig import Rig

        samples = [{"t": 1, "xruns": 0}, {"t": 2, "xruns": 0}]
        run = {"commit": "same", "date": "2026-12-03 12:00"}
        with tempfile.TemporaryDirectory() as folder:
            r = Rig("offline.invalid", folder)
            original = Path(r.save_json("6", "soak-samples", samples, run=run))
            summary = dict(Judges().soak_summary(), samples_sha256=hashlib.sha256(original.read_bytes()).hexdigest())
            r.save_json("6", "soak", summary, run=run)
            r.engine_broken = ("missing voice 5", "6/probe.txt")
            r.verdict("6.1", *judge.soak(summary), evidence="6/soak.json, 6/soak-samples.json")
            r.save_json("6", "soak-samples", [{"t": 3, "xruns": 0}], run=run)
            archive = next(original.parent.glob("soak-samples-*.json"))
            replay = Rig("offline.invalid", folder)
            for _ in range(2):
                rejudge.rejudge(replay, only=["6.1"])
                row = replay.read_json("verdicts.json", {})["6.1"]
                self.assertEqual((row["verdict"], row.get("engine_broken")), (judge.FAILED, list(r.engine_broken)))
                self.assertEqual(set(row["evidence_ids"]), {"6/soak.json", "6/" + archive.name})
            archive.unlink()
            rejudge.rejudge(replay, only=["6.1"])
            row = replay.read_json("verdicts.json", {})["6.1"]
            self.assertEqual(row["verdict"], judge.NOT_YET)
            self.assertNotIn("engine_broken", row)
            r.save_json("6", "soak", dict(summary, pids={"sclang": ["1", "2"]}), run=run)
            rejudge.rejudge(replay, only=["6.1"])
            row = replay.read_json("verdicts.json", {})["6.1"]
            self.assertEqual(row["verdict"], judge.FAILED)
            self.assertIn("sclang restarted", row["what"])
            self.assertNotIn("engine_broken", row)

    def test_historical_soak_replay_matches_its_summary_only_probe(self):
        import rejudge
        from rig import Rig

        with tempfile.TemporaryDirectory() as folder:
            r = Rig("offline.invalid", folder)
            run = {"commit": "same", "date": "2026-12-03 12:00"}
            r.save_json("6", "soak", Judges().soak_summary(), run=run)
            r.save_json("6", "soak-samples", [{"t": 1, "xruns": 0}, {"t": 2, "xruns": 0}], run=run)
            r.engine_broken = ("missing voice 5", "6/probe.txt")
            evidence = "6/soak.json, 6/soak-samples.json, 6/soak-rejudged.json"
            r.verdict("6.1", judge.PASSED, "previous replay", evidence=evidence, judged_from="6/soak.json")
            replay = Rig("offline.invalid", folder)
            rejudge.rejudge(replay, only=["6.1"])
            row = replay.read_json("verdicts.json", {})["6.1"]
            self.assertEqual((row["verdict"], row.get("engine_broken")), (judge.FAILED, list(r.engine_broken)))
            r.save_json("6", "soak", Judges().soak_summary(), run=run)
            rejudge.rejudge(replay, only=["6.1"])
            row = replay.read_json("verdicts.json", {})["6.1"]
            self.assertEqual(row["verdict"], judge.PASSED)
            self.assertNotIn("engine_broken", row)

    def test_factory_replay_keeps_observations_only_with_their_tier_pair(self):
        import rejudge
        from rig import Rig

        items = ("17.4", "17.6", "17.7")
        with tempfile.TemporaryDirectory() as folder:
            r = Rig("offline.invalid", folder)
            run = {"commit": "same", "date": "2026-12-03 12:00"}
            r.save_json("17", "each-set-pi4", Judges().each_set_out(), run=run)
            r.save_json("17", "each-set-cm3-proxy", Judges().cm3_out(), run=run)
            r.engine_broken = ("missing voice 5", "17/probe.txt")
            r.counting = lambda: {"sclang_received": 8, "lua_sent": 8}
            section17.judge_each_set(r)
            replay = Rig("offline.invalid", folder)
            rejudge.rejudge(replay, only=items)
            rows = replay.read_json("verdicts.json", {})
            for item in items:
                self.assertEqual((rows[item]["verdict"], rows[item].get("engine_broken"), rows[item].get("counts")),
                                 (judge.FAILED, list(r.engine_broken), r.counting()))
            r.save_json("17", "each-set-cm3-proxy", Judges().cm3_out(), run=run)
            rejudge.rejudge(replay, only=items)
            rows = replay.read_json("verdicts.json", {})
            self.assertEqual([rows[item]["verdict"] for item in items], [judge.PROXY, judge.NOT_YET, judge.NOT_YET])
            for item in items:
                self.assertNotIn("engine_broken", rows[item])
                self.assertNotIn("counts", rows[item])

            section17.judge_each_set(r)
            os.remove(os.path.join(folder, "17", "each-set-pi4.json"))
            rejudge.rejudge(replay, only=items)
            rows = replay.read_json("verdicts.json", {})
            for item in items:
                self.assertEqual(rows[item]["verdict"], judge.NOT_YET)
                self.assertNotIn("engine_broken", rows[item])

    def test_second_live_factory_tier_keeps_first_tiers_probe_and_uses_new_counts(self):
        from rig import Rig

        with tempfile.TemporaryDirectory() as folder:
            r = Rig("offline.invalid", folder)
            r.save_json("17", "each-set-pi4", Judges().each_set_out())
            r.engine_broken = ("missing mix", "17/pi4-probe.txt")
            r.counting = lambda: {"lua_sent": 5, "sclang_received": 5}
            section17.judge_each_set(r)
            first = r.read_json("verdicts.json", {})["17.4"]
            r.save_json("17", "each-set-cm3-proxy", Judges().cm3_out())
            r.engine_broken = None
            r.counting = lambda: {"lua_sent": 12, "sclang_received": 12}
            section17.judge_each_set(r)
            row = r.read_json("verdicts.json", {})["17.4"]
            self.assertEqual((row["verdict"], row.get("engine_broken"), row["counts"]),
                             (judge.FAILED, first["engine_broken"], r.counting()))
            self.assertEqual(row["probe_ids"], list(first["evidence_ids"].values()))
            r.save_json("17", "each-set-pi4", Judges().each_set_out())
            section17.judge_each_set(r)
            row = r.read_json("verdicts.json", {})["17.4"]
            self.assertEqual(row["verdict"], judge.PROXY)
            self.assertNotIn("engine_broken", row)

    def test_factory_probe_stays_on_an_identified_tier_when_its_partner_lacks_an_id(self):
        import rejudge
        from rig import Rig

        with tempfile.TemporaryDirectory() as folder:
            r = Rig("offline.invalid", folder)
            r.save_json("17", "each-set-pi4", Judges().each_set_out())
            r.engine_broken = ("missing mix", "17/pi4-probe.txt")
            r.counting = lambda: {"lua_sent": 5, "sclang_received": 5}
            section17.judge_each_set(r)
            r.save_json("17", "each-set-cm3-proxy", Judges().cm3_out())
            ledger = r.read_json("runs.json", {})
            del ledger["17/each-set-cm3-proxy.json"]["file_id"]
            r.write_json_atomic("runs.json", ledger)
            for _ in range(2):
                rejudge.rejudge(r, only=["17.4"])
                row = r.read_json("verdicts.json", {})["17.4"]
                self.assertEqual((row["verdict"], row.get("engine_broken")), (judge.FAILED, list(r.engine_broken)))
                self.assertNotIn("counts", row)

    def test_pre_id_grouped_graph_follows_unique_selected_inputs(self):
        from rig import Rig
        import rejudge

        a = {"commit": "aaa", "date": "2026-12-01 10:00"}
        b = {"commit": "bbb", "date": "2026-12-02 12:00"}
        samples = [{"t": 1, "xruns": 0}, {"t": 2, "xruns": 0}]
        for item in ("17.4", "6.1"):
            with self.subTest(item=item), tempfile.TemporaryDirectory() as folder:
                r = Rig("offline.invalid", folder)
                if item == "17.4":
                    r.save_json("17", "each-set-pi4", Judges().each_set_out(), run=a)
                    paths = ["17/each-set-pi4.json"]
                else:
                    r.save_json("6", "soak", Judges().soak_summary(), run=a)
                    r.save_json("6", "soak-samples", samples, run=a)
                    paths = ["6/soak.json", "6/soak-samples.json"]
                ledger = r.read_json("runs.json", {})
                for run in ledger.values():
                    del run["file_id"]
                r.write_json_atomic("runs.json", ledger)
                r.engine_broken = ("old failure", "probe.txt")
                r.counting = lambda: {"lua_sent": 5, "sclang_received": 5}
                r.verdict(item, judge.PASSED, "original", evidence=", ".join(paths))
                if item == "17.4":
                    r.save_json("17", "each-set-cm3-proxy", Judges().cm3_out(), run=b)
                else:
                    r.save_json("6", "soak-samples", samples, run=b)
                for _ in range(2):
                    rejudge.rejudge(r, only=[item])
                    row = r.read_json("verdicts.json", {})[item]
                    self.assertEqual((row["verdict"], row.get("engine_broken")), (judge.FAILED, list(r.engine_broken)))
                    self.assertEqual(row.get("counts"), None if item == "17.4" else r.counting())
                if item == "17.4":
                    r.save_json("17", "each-set-pi4", Judges().each_set_out(), run=a)
                else:
                    r.save_json("6", "soak", Judges().soak_summary(), run=b)
                rejudge.rejudge(r, only=[item])
                row = r.read_json("verdicts.json", {})[item]
                self.assertNotIn("engine_broken", row)
                self.assertIn(row["verdict"], (judge.PROXY, judge.PASSED))

    def test_factory_each_tiers_failed_probe_survives_replacement_of_its_partner(self):
        from rig import Rig
        import rejudge

        for healthy in ("pi4", "cm3-proxy"):
            with self.subTest(healthy=healthy), tempfile.TemporaryDirectory() as folder:
                r = Rig("offline.invalid", folder)
                captures = {"pi4": Judges().each_set_out(), "cm3-proxy": Judges().cm3_out()}
                r.counting = lambda: {"lua_sent": 5, "sclang_received": 5}
                for tier, data in captures.items():
                    r.engine_broken = ("missing stage", tier + "-probe.txt")
                    r.save_json("17", "each-set-" + tier, data)
                    section17.judge_each_set(r)
                r.engine_broken = None
                r.save_json("17", "each-set-" + healthy, captures[healthy])
                for _ in range(2):
                    rejudge.rejudge(r, only=["17.4"])
                    row = r.read_json("verdicts.json", {})["17.4"]
                    other = next(tier for tier in captures if tier != healthy)
                    self.assertEqual((row["verdict"], row.get("engine_broken")),
                                     (judge.FAILED, ["missing stage", other + "-probe.txt"]))

    def test_ambiguous_pre_id_factory_versions_do_not_supply_a_probe(self):
        import rejudge
        from rig import Rig

        with tempfile.TemporaryDirectory() as folder:
            r = Rig("offline.invalid", folder)
            a = {"commit": "aaa", "date": "2026-12-01 10:00"}
            r.save_json("17", "each-set-pi4", Judges().each_set_out(), run=a)
            r.engine_broken = ("old failure", "probe.txt")
            r.write_json_atomic("runs.json", {"17/each-set-pi4.json": a})
            r.verdict("17.4", judge.PASSED, "original", evidence="17/each-set-pi4.json")
            r.save_json("17", "each-set-pi4", Judges().each_set_out(), run=a)
            r.save_json("17", "each-set-cm3-proxy", Judges().cm3_out(), run=a)
            rejudge.rejudge(r, only=["17.4"])
            row = r.read_json("verdicts.json", {})["17.4"]
            self.assertEqual(row["verdict"], judge.PROXY)
            self.assertNotIn("engine_broken", row)

    def test_old_solo_factory_probe_outlasts_a_new_partners_separate_failure(self):
        import rejudge
        from rig import Rig

        with tempfile.TemporaryDirectory() as folder:
            r = Rig("offline.invalid", folder)
            a = {"commit": "aaa", "date": "2026-12-01 10:00"}
            r.save_json("17", "each-set-pi4", Judges().each_set_out(), run=a)
            r.write_json_atomic("runs.json", {"17/each-set-pi4.json": a})
            r.engine_broken = ("Pi failed", "pi.txt")
            r.verdict("17.4", judge.PASSED, "original", evidence="17/each-set-pi4.json")
            r.engine_broken = ("CM3 failed", "cm3.txt")
            r.counting = lambda: {"lua_sent": 9, "sclang_received": 9}
            r.save_json("17", "each-set-cm3-proxy", Judges().cm3_out(), run=dict(a, engine_broken=r.engine_broken))
            section17.judge_each_set(r)
            r.save_json("17", "each-set-cm3-proxy", Judges().cm3_out(), run=dict(a, engine_broken=None))
            rejudge.rejudge(r, only=["17.4"])
            row = r.read_json("verdicts.json", {})["17.4"]
            self.assertEqual((row["verdict"], row.get("engine_broken")), (judge.FAILED, ["Pi failed", "pi.txt"]))

    def test_ambiguous_historical_captures_leave_the_old_verdict_in_place(self):
        import rejudge
        import rig as rigmod
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline.invalid", folder)
            origin = {"commit": "same", "date": "2026-12-03 12:00"}
            data = Section8().setup_evidence()
            for _ in range(2):
                rig.save_json("8", "setup-slot-length", data, run=origin)
            ledger = rig.read_json("runs.json", {})
            rig.write_json_atomic("runs.json", {path: origin for path in ledger})
            rig.engine_broken = ("broken mix", "8/probe-B.txt")
            rig.verdict("8.11", judge.PASSED, "second capture", "8/setup-slot-length.json")
            before = rig.read_json("verdicts.json", {})["8.11"]
            self.assertEqual(rejudge.rejudge(rigmod.Rig("offline.invalid", folder), only=["8.11"]), [])
            self.assertEqual(rig.read_json("verdicts.json", {})["8.11"], before)

    def test_retained_graph_failure_survives_an_independent_unmeasured_reading(self):
        import rejudge
        import rig as rigmod
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline.invalid", folder)
            rig.save_json("8", "setup-slot-length", {})
            rig.engine_broken = ("missing mix", "8/probe-A.txt")
            rig.verdict("8.11", "PASSED", "historical reading", "8/setup-slot-length.json")
            replay = rigmod.Rig("offline.invalid", folder)
            rejudge.rejudge(replay, only=["8.11"])
            row = replay.read_json("verdicts.json", {})["8.11"]
            self.assertEqual(row["verdict"], judge.FAILED)
            self.assertEqual(row["engine_broken"], list(rig.engine_broken))
            self.assertIn("NOT YET", row["what"])
            rig.save_json("8", "setup-slot-length", {})
            rejudge.rejudge(replay, only=["8.11"])
            new = replay.read_json("verdicts.json", {})["8.11"]
            self.assertEqual(new["verdict"], judge.NOT_YET)
            self.assertNotIn("engine_broken", new)

    def test_group_replay_writes_requested_eligible_items_only(self):
        import rejudge
        import rig as rigmod
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline.invalid", folder)
            rig.save_json("3", "pitch-44k", {"tone48": {"dominant_hz": 440}, "tone44": {"dominant_hz": 440}})
            rig.save_json("1388", "load-gaps-high-16s-a", Technique6().load_gaps(16))
            for evidence in ("1388/load-gaps-high-16s-a.json", "refusals/manual.txt"):
                rig.verdict("#1404", "FAILED", "independent manual review", evidence, override="bench reading")
                before = rig.read_json("verdicts.json", {})["#1404"]
                self.assertEqual(rejudge.rejudge(rig, only=["3.2", "#1388"]), ["3.2", "#1388"])
                self.assertEqual(rig.read_json("verdicts.json", {})["#1404"], before)
            self.assertNotIn("#1404", rejudge.rejudge(rig))
            self.assertEqual(rig.read_json("verdicts.json", {})["#1404"], before)

    def test_a_rejudge_keeps_every_hand_override_whatever_its_evidence_names(self):
        # #1800: an override citing the very file a rule judges, on a plain entry (3.2) and a group (6.1),
        # in a plain rejudge (every item) and one that requests them
        import rejudge
        import rig as rigmod
        from pathlib import Path
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline.invalid", folder)
            rig.save_json("3", "pitch-44k", {"tone48": {"dominant_hz": 440.0}, "tone44": {"dominant_hz": 440.2},
                                             "faults": [], "console_coverage": observed_consoles()})
            rig.verdict("3.2", judge.FAILED, "heard: the tone warbles on the device", "3/pitch-44k.json",
                        override="judged by ear at the device")
            rig.save_json("6", "soak", Judges().soak_summary())
            rig.verdict("6.1", judge.FAILED, "heard a dropout at minute 12", "6/soak.json, 6/soak-samples.json",
                        override="heard at the device")
            before = rig.read_json("verdicts.json", {})
            for only in (None, ["3.2", "6.1"]):
                with self.subTest(only=only):
                    written = rejudge.rejudge(rigmod.Rig("offline.invalid", folder), only=only)
                    self.assertNotIn("3.2", written)
                    self.assertNotIn("6.1", written)
                    after = rig.read_json("verdicts.json", {})
                    for item in ("3.2", "6.1"):
                        self.assertEqual(after[item], before[item])
                        self.assertEqual(after[item]["override"], before[item]["override"])
            # the offline judge steps are rejudges too: `rig.sh step rejudge_soak` leaves 6.1's override
            saved = sys.argv
            try:
                sys.argv = ["rig.py", "--host", "device.invalid", "--out", folder, "step", "rejudge_soak"]
                self.assertEqual(rigmod.main(), 0)
            finally:
                sys.argv = saved
            self.assertEqual(rig.read_json("verdicts.json", {})["6.1"], before["6.1"])
            log = Path(rig.log_path).read_text()
            self.assertIn("rejudge 3.2: a hand override (judged by ear at the device): left as it is", log)
            self.assertIn("rejudge 6.1: a hand override (heard at the device): left as it is", log)
            # the offline step's line names the step, not `rejudge` (review of #1800)
            self.assertIn("step rejudge_soak 6.1: a hand override (heard at the device): left as it is", log)

    def test_an_override_is_dropped_only_on_purpose_for_the_items_named_and_logged(self):
        # review of #1800: `rig.sh rejudge ITEM --drop-override REASON` (or an offline step with it) drops the
        # named rows' hand overrides and judges them again; nothing else removes one, and a row nothing judges
        # again keeps its override
        import rig as rigmod
        from pathlib import Path
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline.invalid", folder)
            rig.save_json("3", "pitch-44k", {"tone48": {"dominant_hz": 440.0}, "tone44": {"dominant_hz": 440.2},
                                             "faults": [], "console_coverage": observed_consoles()})
            rig.save_json("6", "soak", Judges().soak_summary())
            for item, evidence in (("3.2", "3/pitch-44k.json"), ("6.1", "6/soak.json"), ("9.9", "9/none.json")):
                rig.verdict(item, judge.FAILED, "typed at the device", evidence, override="a wrong guess")
            before = rig.read_json("verdicts.json", {})

            def run(*arguments):
                saved = sys.argv
                try:
                    sys.argv = ["rig.py", "--host", "device.invalid", "--out", folder, *arguments]
                    return rigmod.main()
                finally:
                    sys.argv = saved

            with self.assertRaises(SystemExit):  # never every override at once
                run("rejudge", "--drop-override", "re-measured")
            with self.assertRaises(SystemExit):  # never on a run that reaches the device
                run("step", "pitch_44k", "--drop-override", "re-measured")
            self.assertEqual(rig.read_json("verdicts.json", {}), before)
            self.assertEqual(run("rejudge", "3.2", "9.9", "--drop-override", "the tone was the cable"), 0)
            after = rig.read_json("verdicts.json", {})
            self.assertNotIn("override", after["3.2"])
            self.assertEqual(after["3.2"]["verdict"], judge.PASSED)
            self.assertEqual(after["6.1"], before["6.1"])  # not named
            self.assertEqual(after["9.9"], before["9.9"])  # nothing judged it again
            # the usage the runner prints names both forms
            for form in ("rejudge ITEM ... --drop-override REASON", "--drop-override REASON --drop-items ITEM"):
                self.assertIn(form, rigmod.__doc__)
            # an offline step drops only the rows named too (`--drop-items`), never every row it writes
            with self.assertRaises(SystemExit):
                run("step", "rejudge_soak", "--drop-override", "the dropout was the recorder")
            # a named row the step never writes is reported by name and the step exits non-zero (round 3)
            self.assertNotEqual(run("step", "rejudge_soak", "--drop-override", "re-measured", "--drop-items", "3.2"),
                                0)
            self.assertEqual(rig.read_json("verdicts.json", {})["6.1"], before["6.1"])
            self.assertEqual(rig.read_json("verdicts.json", {})["3.2"], after["3.2"])
            self.assertIn("step rejudge_soak 3.2: named in --drop-items, but the step does not write it: "
                          "nothing dropped", Path(rig.log_path).read_text())
            # what the step writes is kept beside a mistyped name
            self.assertNotEqual(run("step", "rejudge_soak", "--drop-override", "the dropout was the recorder",
                                    "--drop-items", "6.1,9.9"), 0)
            after = rig.read_json("verdicts.json", {})
            self.assertNotIn("override", after["6.1"])
            self.assertEqual(after["9.9"], before["9.9"])
            log = Path(rig.log_path).read_text()
            self.assertIn("step rejudge_soak 9.9: named in --drop-items, but the step does not write it: "
                          "nothing dropped", log)
            self.assertNotIn("step rejudge_soak 6.1: named in --drop-items", log)
            # a named row the step writes with no override left to drop is reported too
            self.assertNotEqual(run("step", "rejudge_soak", "--drop-override", "again", "--drop-items", "6.1"), 0)
            self.assertIn("step rejudge_soak 6.1: named in --drop-items, but it had no hand override: "
                          "nothing dropped", Path(rig.log_path).read_text())
            self.assertIn("rejudge 3.2: the hand override (a wrong guess) dropped on purpose: the tone was the cable",
                          log)
            self.assertIn("rejudge 9.9: nothing judged it again from saved files: its hand override stays", log)
            self.assertIn("step rejudge_soak 6.1: the hand override (a wrong guess) dropped on purpose: "
                          "the dropout was the recorder", log)
        # a row whose file is missing is not judged again: one line says so, never "dropped" beside it
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline.invalid", folder)
            rig.verdict("3.2", judge.FAILED, "typed at the device", "3/pitch-44k.json", override="a wrong guess")
            before = rig.read_json("verdicts.json", {})
            saved = sys.argv
            try:
                sys.argv = ["rig.py", "--host", "device.invalid", "--out", folder, "rejudge", "3.2",
                            "--drop-override", "re-measured"]
                self.assertEqual(rigmod.main(), 0)
            finally:
                sys.argv = saved
            self.assertEqual(rig.read_json("verdicts.json", {}), before)
            log = Path(rig.log_path).read_text()
            self.assertIn("rejudge 3.2: nothing judged it again from saved files: its hand override stays", log)
            self.assertNotIn("dropped on purpose", log)

    def test_raw_load_graph_fault_follows_only_qualified_cpu_conditions(self):
        import rejudge
        import rig as rigmod
        case = Technique6()
        for suspect, expected in ((case.load_gaps(16), {"#1388", "#1404"}),
                                  (case.load_gaps(300), {"#1404"}),
                                  (case.proxy(), {"#1388"}),
                                  (dict(case.proxy(), tier="high"), set()),
                                  (dict(case.proxy(), core_limits_khz=[300000] * 4), set())):
            with self.subTest(suspect=suspect["slot_seconds"], expected=expected), tempfile.TemporaryDirectory() as folder:
                rig = rigmod.Rig("offline.invalid", folder)
                for seconds in (16, 60, 300):
                    rig.save_json("1388", "load-gaps-high-%ds-a" % seconds, case.load_gaps(seconds))
                rig.save_json("1388", "load-gaps-standard-16s-600mhz-a", case.proxy())
                suspect["engine_broken"] = ["missing mix", "probe/failed.txt"]
                rig.save_json("1388", "load-gaps-case-%ds-b" % suspect["slot_seconds"], suspect)
                rejudge.rejudge(rig, only=["#1388", "#1404"])
                rows = rig.read_json("verdicts.json", {})
                self.assertEqual({item for item, row in rows.items() if row["verdict"] == judge.FAILED}, expected)
                for item in expected:
                    self.assertEqual(rows[item]["engine_broken"], suspect["engine_broken"])

    def test_pooled_replay_keeps_its_failed_probe_and_ignores_an_unrelated_probe(self):
        import rejudge
        import rig as rigmod
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline.invalid", folder)
            case = Technique6()
            for label, data in (("high-16s-a", case.load_gaps(16)), ("high-60s-a", case.load_gaps(60)),
                                ("high-300s-a", case.load_gaps(300)), ("standard-16s-600mhz-a", case.proxy())):
                rig.save_json("1388", "load-gaps-" + label, data)
            rig.note_probe({"engine": True, "voices": 7, "missing": [4], "nodes": []}, "probe/graph.txt")
            section1388.judge_load_gaps(rig)
            replay = rigmod.Rig("offline.invalid", folder)
            replay.engine_broken = ("unrelated", "probe/other.txt")
            rejudge.rejudge(replay, only=["#1388", "#1404"])
            for row in replay.read_json("verdicts.json", {}).values():
                self.assertEqual(row["verdict"], "FAILED")
                self.assertEqual(row["engine_broken"], list(rig.engine_broken))

    def test_a_live_load_gaps_run_replaces_an_override_only_on_the_rows_judged_on_it(self):
        # review of #1800: a run a row only tells (#1388's 300 s figure, #1404's CM3 proxy, the commit before
        # the fix for both) is not what that row's verdict is judged on: a rejudge of it, keeping an override
        import inspect
        import rig as rigmod
        case = Technique6()
        for label, data, replaced in (("standard-16s-600mhz-b", case.proxy(), {"#1388"}),
                                      ("high-300s-b", case.load_gaps(300), {"#1404"}),
                                      ("high-16s-b", case.load_gaps(16, commit=judge.BEFORE_1388_COMMIT), set()),
                                      ("high-16s-c", case.load_gaps(16), {"#1388", "#1404"})):
            with self.subTest(label=label), tempfile.TemporaryDirectory() as folder:
                rig = rigmod.Rig("offline.invalid", folder)
                for name, run in (("high-16s-a", case.load_gaps(16)), ("high-60s-a", case.load_gaps(60)),
                                  ("high-300s-a", case.load_gaps(300)), ("standard-16s-600mhz-a", case.proxy())):
                    rig.save_json("1388", "load-gaps-" + name, run)
                for item in ("#1388", "#1404"):
                    rig.verdict(item, judge.FAILED, "heard at the device", "1388/load-gaps-high-16s-a.json",
                                override="by ear")
                typed = rig.read_json("verdicts.json", {})
                rig.save_json("1388", "load-gaps-" + label, data)
                section1388.judge_load_gaps(rig, live="1388/load-gaps-%s.json" % label)
                rows = rig.read_json("verdicts.json", {})
                for item in ("#1388", "#1404"):
                    if item in replaced:
                        self.assertNotIn("override", rows[item], item)
                    else:
                        self.assertEqual(rows[item], typed[item], item)
        self.assertIn('judge_load_gaps(rig, live="%s/%s.json" % (SECTION, name))', inspect.getsource(section1388.load_gaps))

    def test_pooled_probe_follows_kept_captures_after_another_load(self):
        import rejudge
        import rig as rigmod
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline.invalid", folder)
            case = Technique6()
            for label, data in (("high-16s-a", case.load_gaps(16)), ("high-60s-a", case.load_gaps(60)),
                                ("high-300s-a", case.load_gaps(300)), ("standard-16s-600mhz-a", case.proxy())):
                rig.save_json("1388", "load-gaps-" + label, data)
            rig.engine_broken = ("mix 5 missing", "1388/probe-A.txt")
            section1388.judge_load_gaps(rig)
            rig.engine_broken = None
            rig.save_json("1388", "load-gaps-high-16s-a", case.load_gaps(16))
            rejudge.rejudge(rig, only=["#1388"])
            row = rig.read_json("verdicts.json", {})["#1388"]
            self.assertEqual(row.get("engine_broken"), ["mix 5 missing", "1388/probe-A.txt"])
            # The historic aggregate never identified which of its four inputs was broken.
            # Once a contributor is removed, its old probe cannot be attached to the remaining runs.
            kept = next(name for name in os.listdir(rig.folder("1388")) if name.startswith("load-gaps-high-16s-a-"))
            os.unlink(os.path.join(rig.folder("1388"), kept))
            rejudge.rejudge(rig, only=["#1388"])
            self.assertNotIn("engine_broken", rig.read_json("verdicts.json", {})["#1388"])

    def test_load_probe_belongs_to_the_cohort_each_rule_measures(self):
        import rejudge
        import rig as rigmod
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline.invalid", folder)
            case = Technique6()
            for label, data in (("high-16s-a", case.load_gaps(16)), ("high-60s-a", case.load_gaps(60)),
                                ("high-300s-a", case.load_gaps(300)), ("standard-16s-600mhz-a", case.proxy())):
                data["engine_broken"] = ["proxy mix missing", "1388/proxy-probe.txt"] if label.startswith("standard") else None
                rig.save_json("1388", "load-gaps-" + label, data)
            rejudge.rejudge(rig, only=["#1388", "#1404"])
            rows = rig.read_json("verdicts.json", {})
            self.assertEqual(rows["#1388"].get("engine_broken"), ["proxy mix missing", "1388/proxy-probe.txt"])
            self.assertEqual(rows["#1404"]["verdict"], judge.PASSED)
            os.remove(os.path.join(rig.folder("1388"), "load-gaps-high-60s-a.json"))
            rejudge.rejudge(rig, only=["#1388"])
            row = rig.read_json("verdicts.json", {})["#1388"]
            self.assertEqual(row["verdict"], judge.FAILED)
            self.assertIn("proxy-probe.txt", row["what"])
            self.assertIn("NOT YET", row["what"])

    def test_text_only_probe_survives_all_count_formats(self):
        import rejudge
        import rig as rigmod
        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("offline.invalid", folder)
            rig.save_json("3", "pitch-44k", {"tone48": {"dominant_hz": 440}, "tone44": {"dominant_hz": 440}})
            broken = "engine broken: missing mix (3/probe.txt); the step's own reading: PASSED: in tune"
            for counts in (None, {"lua_sent": 10, "sclang_received": 9}, {"lua_sent": 10, "sclang_received": 10}):
                with self.subTest(counts=counts):
                    text, _ = judge.with_counts(broken, counts)
                    rig.write_json_atomic("verdicts.json", {"3.2": {"verdict": "FAILED", "what": text,
                                                                    "evidence": "3/pitch-44k.json"}})
                    rejudge.rejudge(rig, only=["3.2"])
                    row = rig.read_json("verdicts.json", {})["3.2"]
                    self.assertEqual((row["verdict"], row.get("engine_broken"), row["counts"]),
                                     ("FAILED", ["missing mix", "3/probe.txt"], counts))

    def test_rejudge_writes_the_verdicts_again_from_the_saved_evidence_with_no_device(self):
        import rig as rigmod
        import rejudge
        with tempfile.TemporaryDirectory() as folder:
            r = rigmod.Rig("device.invalid", folder, results_path=os.path.join(folder, "R.md"))
            r.save_json("4", "variation", {"rising": {"0": 0.69, "100": 0.34}, "spread": {"0": 0.2, "12": 6.71},
                                           "in_scale": {"on": 0.91, "off": 0.49}})
            done = rejudge.rejudge(r)
            self.assertIn("4.3", done)
            self.assertEqual(r.read_json("verdicts.json", {})["4.3"]["verdict"], "NOT YET")

    def test_rejudge_names_each_file_a_judge_also_reads_that_the_folder_lacks(self):
        # a new output folder given only a step's own file is judged without the background, the consoles
        # before the reloads or #1391's other files: rejudge says which, by name
        import rig as rigmod
        import rejudge
        with tempfile.TemporaryDirectory() as folder:
            r = rigmod.Rig("device.invalid", folder, results_path=os.path.join(folder, "R.md"))
            r.save_json("7", "seven-synths", {"tier": "standard", "cpu_limited": True})
            # Both files belong to one measured device commit.
            r.write_json_atomic("expected.json", {"commit": "aa1234"})
            r.save_json("1391", "count-proof", {})
            r.save_json("1391", "hook-cost", {"runs": []})
            rejudge.rejudge(r, only=["7.2", "#1391"])
            with open(os.path.join(folder, "rig.log"), encoding="utf-8") as handle:
                log = handle.read()
            for name in ("1391/raw-loss.json", "1391/lateness.json", "1391/silent-voices.json"):
                self.assertIn("no %s" % name, log)
            self.assertNotIn("no xruns/xr600.json", log)
            self.assertNotIn("no 1391/hook-cost.json", log)
            self.assertIn("[!L]*/sclang-*.txt", " ".join(rejudge.AUXILIARY["#1386"]))

    def test_a_verdict_records_the_commit_and_the_date_of_the_run_its_evidence_comes_from(self):
        import rig as rigmod
        with tempfile.TemporaryDirectory() as folder:
            r = rigmod.Rig("device.invalid", folder, results_path=os.path.join(folder, "R.md"))
            r.write_json_atomic("expected.json", {"commit": "abcdef1234567890"})
            r.save_json("3", "take-save", {"take_status": "loaded"})
            r.verdict("3.1", "PASSED", "saw it", "3/take-save.json, 3/rig-take-*")
            entry = r.read_json("verdicts.json", {})["3.1"]
            self.assertEqual(entry["commit"], "abcdef1234567890")
            self.assertRegex(entry["date"], r"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}$")
            # a later check against another commit does not change where the saved evidence came from
            r.write_json_atomic("expected.json", {"commit": "9999999999999999"})
            r.verdict("3.1", "PASSED", "saw it again", "3/take-save.json", judged_from="3/take-save.json")
            self.assertEqual(r.read_json("verdicts.json", {})["3.1"]["commit"], "abcdef1234567890")
            with open(os.path.join(folder, "R.md"), encoding="utf-8") as handle:
                text = handle.read()
            self.assertIn("| abcdef12, %s |" % entry["date"][:10], text)
            self.assertIn("abcdef12 (1 row)", text.split("| Section |")[0])

    def test_a_verdict_from_evidence_saved_before_commits_were_recorded_says_so(self):
        import rig as rigmod
        with tempfile.TemporaryDirectory() as folder:
            r = rigmod.Rig("device.invalid", folder, results_path=os.path.join(folder, "R.md"))
            r.write_json_atomic("expected.json", {"commit": "abcdef1234567890"})
            os.makedirs(os.path.join(folder, "3"))
            with open(os.path.join(folder, "3", "pitch-44k.json"), "w", encoding="utf-8") as handle:
                handle.write("{}")
            os.utime(os.path.join(folder, "3", "pitch-44k.json"), (1764670000, 1764670000))
            r.verdict("3.2", "PASSED", "in tune", "3/pitch-44k.json", judged_from="3/pitch-44k.json")
            entry = r.read_json("verdicts.json", {})["3.2"]
            self.assertIsNone(entry["commit"])
            self.assertTrue(entry["date"].startswith("2025-12-02"), entry)
            with open(os.path.join(folder, "R.md"), encoding="utf-8") as handle:
                text = handle.read()
            self.assertIn("| commit not recorded, evidence saved 2025-12-02 |", text)
            self.assertIn("commit not recorded (1 row)", text.split("| Section |")[0])

    def test_rejudge_keeps_a_counted_step_s_counts_and_a_broken_engine(self):
        import rig as rigmod
        import rejudge
        with tempfile.TemporaryDirectory() as folder:
            r = rigmod.Rig("device.invalid", folder, results_path=os.path.join(folder, "R.md"))
            r.save_json("4", "variation", {"rising": {"0": 0.69, "100": 0.34}, "spread": {"0": 0.2, "12": 6.71},
                                           "in_scale": {"on": 0.91, "off": 0.49}})
            r.counting = lambda: {"sclang_received": 90, "lua_sent": 100}
            r.verdict("4.3", "NOT YET", "the step's text", "4/variation.json")
            r.counting = None
            r.save_json("3", "pitch-44k", {"console_coverage": observed_consoles(), "tone48": {"dominant_hz": 441.0}, "tone44": {"dominant_hz": 440.5}})
            r.note_probe({"engine": True, "voices": 7, "missing": [3], "nodes": []}, "3/probe.txt")
            r.verdict("3.2", "PASSED", "in tune", "3/pitch-44k.json")
            r.engine_broken = None
            # verdicts written before the counts were stored: read from their own text
            old = r.read_json("verdicts.json", {})
            old["3.3"] = {"verdict": "NOT YET", "what": "the save. In-band counts: 335 of 335 engine commands received "
                          "in this step: none lost (not #1391)", "evidence": "3/long-save.json"}
            r.write_json_atomic("verdicts.json", old)
            r.save_json("3", "long-save", {"flashes": [], "gaps": []})
            recurrences = len(r.read_json("recurrences.json", {}).get("#1391", []))
            rejudge.rejudge(r, only=["4.3", "3.2", "3.3"])
            verdicts = r.read_json("verdicts.json", {})
            self.assertIn("#1391: 10 of 100 engine commands lost", verdicts["4.3"]["what"])
            self.assertEqual(verdicts["3.2"]["verdict"], "FAILED")
            self.assertIn("engine broken: #1386 recurrence", verdicts["3.2"]["what"])
            self.assertIn("335 of 335 engine commands received", verdicts["3.3"]["what"])
            self.assertEqual(len(r.read_json("recurrences.json", {}).get("#1391", [])), recurrences)  # not again

    def test_rejudge_covers_every_verdict_a_step_computes_or_says_why_not(self):
        import rejudge
        items, by_name = set(), {}
        for name in sorted(os.listdir(HERE)):
            if name.endswith(".py") and name not in ("tests.py", "rig.py", "rejudge.py"):
                with open(os.path.join(HERE, name), encoding="utf-8") as handle:
                    text = handle.read()
                items |= set(re.findall(r'rig\.verdict\("([^"]+)"', text))
                for variable in re.findall(r"rig\.verdict\((?!\")([A-Za-z_][\w.\[\]]*)", text):
                    by_name.setdefault(name, []).append(variable)
        # a verdict whose item is a variable: each such call named here with the items it can take, so a new one
        # fails until it is (rig.py's hand verdict and rejudge's own writes left out)
        self.assertEqual(by_name, {name: [v for v, _ in calls] for name, calls in VERDICTS_BY_VARIABLE.items()})
        for calls in VERDICTS_BY_VARIABLE.values():
            for _, named in calls:
                items |= set(named)
        covered = rejudge.covered()
        self.assertEqual(items - covered - set(rejudge.NOT_REJUDGED), set())
        self.assertFalse(covered & set(rejudge.NOT_REJUDGED))
        for item, why in rejudge.NOT_REJUDGED.items():
            self.assertTrue(len(why) > 20, item)
        for item in ("17.4", "17.6", "17.7", "#1386", "#1387", "#1384", "6.1", "3.1", "17.1", "17.8", "#1382"):
            self.assertIn(item, covered)

    def test_rejudge_judges_a_group_and_a_plain_row_with_no_device(self):
        import rig as rigmod
        import rejudge
        with tempfile.TemporaryDirectory() as folder:
            r = rigmod.Rig("device.invalid", folder, results_path=os.path.join(folder, "R.md"))
            r.device = None  # nothing may reach a device
            sound = {"silent": False, "rms_db": [-20.0, -20.0], "peak_db": [-9.0, -9.0], "flat_tops": [0, 0],
                     "zero_runs": [0, 0], "dropouts": [0, 0], "clicks": [0, 0]}
            entry = {"ends_on": {"scene": "1", "name": "tide one"}, "patterns_on": "true", "faults": [], "scenes": [1],
                     "still": {"1": sound}, "steps": {"1": sound}, "first_scene_name": "tide one",
                     "console": ["scenes loaded from /home/we/dust/code/strata/factory/tide/set.scenes.data"]}
            r.save_json("17", "each-set-pi4", {"tide": entry})
            r.save_json("3", "pitch-44k", {"tone48": {"dominant_hz": 441.0}, "tone44": {"dominant_hz": 440.5}, "faults": []})
            done = rejudge.rejudge(r)
            verdicts = r.read_json("verdicts.json", {})
            for item in ("17.4", "17.6", "17.7", "3.2"):
                self.assertIn(item, done)
                self.assertIn(item, verdicts)
            self.assertEqual(verdicts["17.4"]["verdict"], "NOT YET")


class CounterSessions(unittest.TestCase):
    def test_counted_step_unwinds_after_each_partial_install(self):
        from unittest.mock import Mock, patch
        for fail_at in (section17.LUA_COUNT_ON, section17.SC_COUNT_ON, section17.LUA_ZERO):
            with self.subTest(fail_at=fail_at):
                rig, workload, calls = Mock(), Mock(), []
                def send(code, wait, until):
                    calls.append(code)
                    if code == fail_at or (fail_at == section17.LUA_ZERO and until.startswith("rig-zeroed ")):
                        raise KeyboardInterrupt("startup")
                    return until + "\n"
                rig.device.lua.side_effect = rig.device.sc.side_effect = send
                with patch.dict(sections.STEPS, reverb_cost=workload), self.assertRaisesRegex(KeyboardInterrupt, "startup"):
                    sections.run_step(rig, "reverb_cost")
                workload.assert_not_called()
                self.assertEqual(calls[-2:], [section17.SC_COUNT_OFF, section17.LUA_COUNT_OFF])

    def test_quiet_setup_puts_the_running_transport_back_on_interrupt(self):
        from unittest.mock import Mock, patch
        rig, workload = Mock(), Mock()
        rig.device.lua_value.side_effect = ["true", "playing", KeyboardInterrupt("fade")]
        with patch.dict(sections.STEPS, file_start=workload), self.assertRaisesRegex(KeyboardInterrupt, "fade"):
            sections.run_step(rig, "file_start")
        workload.assert_not_called()
        recovery = rig.report.call_args.args[0]
        self.assertIn('params:set("scene_sequencer_enabled", 1)', recovery)
        self.assertIn("if not rig.state().pattern_playing then pattern_clock_start()", recovery)

    def test_restoring_quantized_playback_resumes_its_clock_immediately(self):
        from unittest.mock import Mock
        rig = Mock()
        late.unquiet_strata(rig, {"tour": False, "patterns": True})
        restore = rig.report.call_args.args[0]
        program = """
package.path = "test/?.lua;" .. package.path
local h = require("helpers")
local context = h.load_strata()
h.finish_startup(context)
local rig = dofile("test/device/driver.lua")
params:set("quantize_actions", 3)
pattern_clock_start()
pattern_clock_stop()
%s
assert(rig.state().lib.sequencer.play_state() == "playing", rig.state().lib.sequencer.play_state())
h.remove_tree(h.data_root)
""" % restore
        code, output = Gate1391().run_lua(program)
        self.assertEqual(code, 0, output)

    def test_quiet_setup_leaves_an_armed_player_start_on_its_original_beat(self):
        from unittest.mock import Mock
        rig = Mock()
        rig.device.lua_value.side_effect = ["false", "armed", "false"]
        with self.assertRaisesRegex(norns.RigError, "armed"):
            late.quiet_strata(rig)
        rig.report.assert_not_called()

    def test_hook_cost_partial_install_attempts_both_removals(self):
        from unittest.mock import Mock
        for lost_reply in ("closed", "empty"):
            with self.subTest(lost_reply=lost_reply):
                rig, calls = Mock(), []
                def send(code, wait, until):
                    calls.append(code)
                    if code == section17.SC_COUNT_ON:
                        if lost_reply == "closed":
                            raise ConnectionError("installed, reply lost")
                        return ""
                    return until + "\n"
                rig.device.lua.side_effect = rig.device.sc.side_effect = send
                with self.assertRaisesRegex((ConnectionError, norns.RigError), "reply"):
                    section1391.switches_loss(rig, True)
                self.assertEqual(calls[-2:], [section17.SC_COUNT_OFF, section17.LUA_COUNT_OFF])
                self.assertFalse(any("rig.start_all()" in call.args[0] for call in rig.report.call_args_list))

    def test_dedicated_counts_attempts_each_cleanup_on_both_repl_failures(self):
        import section3
        from unittest.mock import Mock, patch
        for failure in (section17.SC_COUNT_ON, section17.SC_COUNT_OFF, section17.LUA_COUNT_OFF):
            with self.subTest(failure=failure):
                rig, calls = Mock(), []
                def send(code, wait, until):
                    calls.append(code)
                    if code == failure:
                        raise KeyboardInterrupt("REPL failed")
                    return until + "\n"
                rig.device.lua.side_effect = rig.device.sc.side_effect = send
                with patch.object(section3, "saved_paths_before", return_value={"kept"}), \
                        patch.object(section3, "remove_new_saves") as remove, \
                        self.assertRaisesRegex(KeyboardInterrupt, "REPL failed"):
                    section17.drops_by_event(rig, "")
                self.assertEqual(calls[-2:], [section17.SC_COUNT_OFF, section17.LUA_COUNT_OFF])
                remove.assert_called_once_with(rig, {"kept"})

    def test_counter_read_matches_each_marker_even_at_the_same_sent_count(self):
        from unittest.mock import Mock, patch
        rig, markers = Mock(), []
        rig.count_epoch = "a" * 32
        stale_polls = []
        def lua(code, wait, until):
            marker = re.search(r'/rig/read/([0-9a-f]+)/', code).group(1)
            marker += "-" + rig.count_epoch
            markers.append(marker)
            sent = 1 if len(markers) == 1 else 4
            return "rig-names-lua %s %d voiceOn=%d\n" % (marker, sent, sent)
        def sc(code, wait, until):
            if len(markers) == 2 or (len(markers) == 3 and not stale_polls):
                if len(markers) == 3:
                    stale_polls.append(True)
                return "rig-result %s 1 1 voiceOn=1\n" % markers[0]
            sent = 1 if len(markers) == 1 else 4
            received = 3 if len(markers) == 3 else sent
            return "rig-result %s %d %d voiceOn=%d\n" % (markers[-1], received, sent, received)
        rig.device.lua.side_effect, rig.device.sc.side_effect = lua, sc
        with patch.object(section17.time, "sleep"):
            self.assertEqual(section17.read_counts(rig)["sclang_received"], 1)
            self.assertIsNone(section17.read_counts(rig))
            self.assertEqual(section17.read_counts(rig)["sclang_received"], 3)
        self.assertEqual(len(set(markers)), 3)

    def test_live_counter_read_requires_both_snapshots_to_reconcile(self):
        from unittest.mock import Mock, patch
        for lua, sc in (("old 2 voiceOn=2", "TOKEN 2 2 voiceOn=2"),  # old Lua print
                        ("TOKEN 1 voiceOn=1", "TOKEN 1 2 voiceOn=1"),  # different sent at marker
                        ("TOKEN 4 voiceOn=3", "TOKEN 3 4 voiceOn=3"),  # missing Lua name
                        ("TOKEN 4 voiceOn=4", "TOKEN 3 4 voiceOn=2"),  # missing sclang name
                        ("TOKEN 1 voiceOn=1", "TOKEN 1 1 voiceOff=1")):
            with self.subTest(lua=lua, sc=sc):
                rig = Mock()
                rig.count_epoch = "a" * 32
                def send_lua(code, wait, until):
                    marker = re.search(r'/rig/read/([0-9a-f]+)/', code).group(1)
                    marker += "-" + rig.count_epoch
                    rig.device.sc.return_value = "rig-result " + sc.replace("TOKEN", marker) + "\n"
                    return "rig-names-lua " + lua.replace("TOKEN", marker) + "\n"
                rig.device.lua.side_effect = send_lua
                with patch.object(section17.time, "sleep"):
                    self.assertIsNone(section17.read_counts(rig))

    @unittest.skipUnless(shutil.which("sclang"), "requires local sclang")
    def test_sclang_requires_this_trials_reset_even_when_both_mixes_and_totals_repeat(self):
        import subprocess
        from pathlib import Path
        from unittest.mock import Mock, patch

        before, missed, after = ("a" * 32, "b" * 32, "c" * 32)
        code = [section17.SC_COUNT_ON]
        def deliver(path):
            code.append("~rigCount.(['%s'])" % path)
        deliver("/rig/zero/" + before)
        for _ in range(4):
            deliver("/command/voiceOn")
        deliver("/rig/read/first/4")
        code.append(section17.SC_READ)
        # The second reset and all four commands are lost, the read arrives.
        deliver("/rig/read/second/4")
        code.append(section17.SC_READ)
        deliver("/rig/zero/" + after)
        deliver("/command/voiceOn")  # three real losses after a confirmed reset
        deliver("/rig/read/third/4")
        code.extend([section17.SC_READ, section17.SC_COUNT_OFF, "0.exit"])
        with tempfile.TemporaryDirectory() as folder:
            program = Path(folder, "count.scd")
            program.write_text("(\n" + ";\n".join(code) + ";\n)\n")
            env = dict(os.environ, QT_QPA_PLATFORM="offscreen", QTWEBENGINE_DISABLE_SANDBOX="1")
            run = subprocess.run(["sclang", "-D", "-u", "0", str(program)], env=env, text=True,
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=25)
            self.assertEqual(run.returncode, 0, run.stdout)
        rig = Mock()
        rig.device.sc.return_value = run.stdout
        for read, epoch, received in (("first", before, 4), ("second", missed, None), ("third", after, 1)):
            rig.count_epoch = epoch
            rig.device.lua.return_value = "rig-names-lua %s-%s 4 voiceOn=4\n" % (read, epoch)
            with patch.object(section17.uuid, "uuid4", return_value=Mock(hex=read)), patch.object(time, "sleep"):
                counts = section17.read_counts(rig)
                self.assertEqual(counts and counts["sclang_received"], received, run.stdout)

    def test_an_archive_with_contradictory_counts_cannot_prove_the_gate(self):
        fixture = Gate1391()
        proof = fixture.proof()
        proof["paced"]["counts"]["sclang_names"]["voiceOff"] = 1
        self.assertFalse(judge.count_proof(proof)[0])
        self.assertNotEqual(judge.gate_1391(proof, fixture.gated(), fixture.unpaced())[0], judge.PASSED)
        self.assertIsNone(judge.counts_lost(proof["paced"]["counts"]))

    def test_inconsistent_snapshot_cannot_clear_a_counted_verdict(self):
        for counts in ({"lua_names": {"voiceOn": 4}, "sclang_names": {"voiceOn": 1}},
                       {"lua_names": {"voiceOn": 1}},
                       {"lua_names": {"voiceOn": 1}, "sclang_names": {"voiceOff": 1}}):
            with self.subTest(counts=counts):
                text, lost = judge.with_counts("a measured failure", dict(counts, lua_sent=1, sclang_received=1))
                self.assertIn("counts unread", text)
                self.assertFalse(lost)


class Counting(unittest.TestCase):
    def test_counting_off_takes_out_the_lua_wrapper_even_when_sclang_s_removal_fails(self):
        class Device:
            def __init__(self):
                self.lua_sent = []

            def sc(self, code, wait=0, until=None):
                raise norns.RigError("sclang's REPL is down")

            def lua(self, code, wait=0, until=None):
                self.lua_sent.append(code)
                return "rig-count off"

        class Rig:
            device = Device()
            counting = object()
            logged = []

            def log(self, text):
                self.logged.append(text)
        with self.assertRaises(norns.RigError):
            section17.counting_off(Rig)
        self.assertEqual(Rig.device.lua_sent, [section17.LUA_COUNT_OFF])
        self.assertIsNone(Rig.counting)

    def test_a_counted_event_keeps_its_evidence_when_a_socket_read_is_missing(self):
        from unittest.mock import MagicMock, patch

        rig = MagicMock()
        rig.device.lua.side_effect = lambda code, wait, until: until
        take = {"number": 4, "states": ["recording", "ended"]}
        for readings in (({}, {"DF20": 0}), ({"DF20": 0}, {})):
            with self.subTest(readings=readings), patch.object(section17, "drops", side_effect=readings), \
                    patch.object(section17, "read_counts", return_value={"lua_sent": 1, "sclang_received": 1}), \
                    patch.object(section17.time, "sleep"):
                event = section17.counted(rig, "recording", lambda: take, evidence_key="take")
                self.assertIsNone(event["df20_rise"])
                self.assertEqual(event["take"], take)
                self.assertIn("DF20 unread", judge.event_text(event))

    def test_the_counts_by_name_are_read_from_each_side_s_line(self):
        # each side names the commands it counted in the span: matron's
        # print and sclang's post, `name=count` joined by spaces
        def parse(line):
            return section17.parse_snapshot(line, "rig-names-lua", "abc", 1)
        self.assertEqual(parse("x\nrig-names-lua abc 127 voiceOn=7 setGrainParam=120\n"),
                         ([127], {"voiceOn": 7, "setGrainParam": 120}))
        self.assertEqual(parse("rig-names-lua abc 0 \n"), ([0], {}))
        for line in ("rig-names-lua old 0\n", "rig-names-lua abc nil\n",
                     "rig-names-lua abc 1 broken\n", "rig-names-lua abc 2 a=1 a=1\n", "rig-names-lua abc 0"):
            self.assertIsNone(parse(line))

    def test_the_lost_commands_are_named_from_both_sides_counts(self):
        counts = {"lua_sent": 130, "sclang_received": 121,
                  "lua_names": {"voiceOn": 7, "setGrainParam": 120, "loadBuffer": 3},
                  "sclang_names": {"voiceOn": 7, "setGrainParam": 111, "loadBuffer": 3}}
        self.assertEqual(section17.names_lost(counts), {"setGrainParam": 9})
        # a name only sclang heard (sent around matron's count) is told as a negative
        counts["sclang_names"]["checkCommands"] = 2
        self.assertEqual(section17.names_lost(counts), {"setGrainParam": 9, "checkCommands": -2})
        self.assertEqual(section17.names_lost({"lua_sent": 1, "sclang_received": 1}), None)

    def test_the_counting_hooks_count_by_name_and_zero_and_read_the_names_in_band(self):
        self.assertIn("_norns.rig_names", section17.LUA_COUNT_ON)
        self.assertIn("_norns.rig_names = {}", section17.LUA_ZERO)
        self.assertLess(section17.LUA_ZERO.index("/rig/zero"), section17.LUA_ZERO.index("_norns.rig_names = {}"))
        self.assertIn("rig-names-lua", section17.LUA_READ)
        self.assertLess(section17.LUA_READ.index("/rig/read/"), section17.LUA_READ.index("rig-names-lua"))
        self.assertIn("~rigNamesAt = ~rigPaths.copy", section17.SC_COUNT_ON)
        self.assertIn("~rigPaths = nil", section17.SC_COUNT_OFF)

    def test_sclang_s_hook_counts_a_path_it_has_seen_with_one_lookup(self):
        # the hook runs for every message sclang receives, the server's
        # replies too: a string made per message slowed sclang enough to lose
        # more commands with the hooks on (1391/hook-cost.json)
        fast = section17.SC_COUNT_ON[section17.SC_COUNT_ON.index("~rigCount = ~rigCount ??"):]
        fast = fast[:fast.index("{ s = ")]
        self.assertIn("if (c.notNil) { ~rigPaths[p] = c + 1 }", fast)
        self.assertNotIn("asString", fast)
        self.assertNotIn("beginsWith", fast)


class Gate1391(unittest.TestCase):
    def setUp(self):
        inside_window(self)  # these steps' stand-ins run inside the set-aside window (#1792)

    def test_replay_logs_only_diagnostics_missing_from_the_selected_commit(self):
        from pathlib import Path
        import rejudge
        from rig import Rig
        with tempfile.TemporaryDirectory() as folder:
            r = Rig("offline.invalid", folder)
            a = {"commit": "aaaa", "date": "2026-12-03 10:00"}
            b = dict(a, commit="bbbb")
            for name, data in [("count-proof", self.proof()), ("unpaced", self.unpaced()),
                               ("gated", self.gated()), ("silent-voices", self.silent(differing=[2]))]:
                r.save_json("1391", name, data, run=a)
            path = Path(r.save_json("1391", "silent-voices", self.silent(), run=b))
            path.unlink()
            r.save_json("1391", "hook-cost", {"runs": []}, run=b)
            rejudge.rejudge(r, only=["#1391"])
            row = r.read_json("verdicts.json", {})["#1391"]
            archive = next(Path(folder, "1391").glob("silent-voices-*.json"))
            self.assertEqual(row["verdict"], judge.FAILED)
            self.assertIn(archive.name, row["evidence"])
            log = Path(r.log_path).read_text()
            self.assertIn(archive.name, log)
            self.assertNotIn("no 1391/silent-voices.json", log)
            self.assertIn("no 1391/hook-cost.json", log)

    """#1391's device check: the gate's counts, repairs and the engine's
    voices against Lua's."""


    def test_each_side_s_voices_are_read_from_its_line(self):
        lua = section1391.parse_voices("x\nrig-voices-lua 0,0,1 1,2,0\n", "rig-voices-lua")
        self.assertEqual(lua, [{"source": 0, "type": 0, "running": 1}, {"source": 1, "type": 2, "running": 0}])
        sc = section1391.parse_voices("rig-voices-sc 0,0,1,1 1,2,0,0", "rig-voices-sc")
        self.assertEqual(sc[0], {"source": 0, "type": 0, "running": 1, "voice_synth": 1})
        self.assertIsNone(section1391.parse_voices("nothing", "rig-voices-sc"))

    def lua_and_engine(self, engine_source=0, engine_running=1, voice_synth=1):
        lua = [{"source": 0, "type": 0, "running": 1}]
        engine = [{"source": engine_source, "type": 0, "running": engine_running, "voice_synth": voice_synth}]
        good_lua, good_engine = self.voice_rows()
        return lua + good_lua[1:], engine + good_engine[1:]

    def test_a_voice_differs_only_when_it_differs_in_every_read(self):
        same = self.lua_and_engine()
        wrong = self.lua_and_engine(engine_source=1, voice_synth=0)
        self.assertEqual(section1391.voice_mismatches([same, same], 2), [])
        # a read taken while a command was in flight differs once: not a mismatch
        self.assertEqual(section1391.voice_mismatches([wrong, same], 2), [])
        # on a buffer in the engine while Lua shows its synth: the source and the missing voice synth
        self.assertEqual(section1391.voice_mismatches([wrong, wrong], 2),
                         [{"voice": 1, "field": "source", "lua": 0, "engine": 1},
                          {"voice": 1, "field": "voice_synth", "lua": 1, "engine": 0}])
        # a running synth-source voice with no voice synth (#1391's silent voice)
        silent = self.lua_and_engine(voice_synth=0)
        self.assertEqual(section1391.voice_mismatches([silent, silent], 2),
                         [{"voice": 1, "field": "voice_synth", "lua": 1, "engine": 0}])
        self.assertEqual(section1391.voice_mismatches([]), [{"voice": None, "field": "no read", "lua": None,
                                                              "engine": None}])

    def test_gate_replays_all_three_seven_voice_readings_even_with_cached_match(self):
        import copy
        mine, theirs = self.voice_rows()
        paced = self.gated()
        row = paced["events"][0]
        for raw in ([[mine, theirs[:1]]] * 3, [[mine, theirs]] * 2,
                    [[mine, [*theirs[:-1], {"source": 0}]]] * 3, [[mine, theirs], [None, None], [mine, theirs]]):
            row["reads"] = copy.deepcopy(raw)
            self.assertEqual(judge.gate_1391(self.proof(), paced, self.unpaced())[0], judge.NOT_YET)
        partial = copy.deepcopy(theirs[:-1])
        partial[0]["voice_synth"] = 0
        row["reads"] = [[mine,partial]] * 3
        self.assertEqual(judge.gate_1391(self.proof(), paced, self.unpaced())[0], judge.FAILED)

    def voice_rows(self):
        return ([{"source":0, "type":0,"running":1} for _ in range(7)],
                [{"source":0, "type":0,"running":1,"voice_synth":1} for _ in range(7)])

    def test_old_one_read_mismatch_summary_cannot_establish_a_persistent_fault(self):
        wrong = {"voice": 1, "field": "running", "lua": 1, "engine": 0}
        gate = self.gated()
        gate["events"][0].update(reads=self.raw_voices([wrong], 1), mismatches=[wrong])
        self.assertEqual(judge.gate_1391(self.proof(), gate, self.unpaced())[0], judge.NOT_YET)
        gate["events"][0]["reads"] = self.raw_voices([wrong], 3)
        for mine, theirs in gate["events"][0]["reads"]:
            del theirs[-1]
        self.assertEqual(judge.gate_1391(self.proof(), gate, self.unpaced())[0], judge.FAILED)

    def gate_device(self, clamp_refill=False):
        from unittest.mock import Mock

        # Run the actual matron chunks in Lua behind a stand-in REPL.
        program = ["""
local values = {commands_per_window = 85, refill_per_window = 47, checks = true}
local settings = setmetatable({}, {__index = values, __newindex = function(_, key, value)
  if %s and key == "refill_per_window" and value == 50 then value = 45 end
  values[key] = value
end})
rig = {state = function() return {lib = {engine_gate = {settings = settings}}} end}
""" % ("true" if clamp_refill else "false")]

        def lua(chunk, wait, until):
            if until != "rig-gate":
                return until
            program.append(chunk)
            code, output = self.run_lua("\n".join(program))
            self.assertEqual(code, 0, output)
            return output

        rig = Mock()
        rig.device.lua.side_effect = lua
        rig.device.sc.side_effect = lambda code, wait, until: until if until.startswith(("rig-count ", "rig-trace off")) else ""
        return rig

    def test_the_refill_is_read_back_and_both_cleanups_restore_all_settings_on_failure(self):
        from unittest.mock import patch

        for scope in (section1391.with_counting, trace1391.with_trace):
            with self.subTest(scope=scope.__name__):
                rig = self.gate_device()

                def interrupted(found):
                    self.assertEqual(found, {"window": 85, "refill": 47, "checks": True})
                    read = section1391.gate_settings(rig, window=100, refill=30, checks=False)
                    self.assertEqual(read, {"window": 100, "refill": 30, "checks": False})
                    raise RuntimeError("the trial failed")

                with patch.object(section1391, "repairs", return_value=0), patch.object(time, "sleep"):
                    with self.assertRaisesRegex(RuntimeError, "the trial failed"):
                        scope(rig, interrupted)
                self.assertEqual(section1391.gate_settings(rig), {"window": 85, "refill": 47, "checks": True})

    @unittest.skipUnless(shutil.which("sclang"), "no sclang on PATH")
    def test_a_killed_trace_then_a_script_load_leaves_the_new_engine_s_function(self):
        # #1797: the trace puts a function back only on the OSCdef it wrapped
        from pathlib import Path
        import socket
        import subprocess
        on, off = trace1391.SC_TRACE_ON, trace1391.SC_TRACE_OFF
        program = """(
var oldF = { arg msg; "rig-probe old".postln }, newF = { arg msg; "rig-probe new".postln };
// killed then a script load: the engine's OSCdefs freed and made again
OSCdef(\\voiceOn, oldF, '/command/voiceOn');
%(on)s;
OSCdef(\\voiceOn).free;
OSCdef(\\voiceOn, newF, '/command/voiceOn');
%(on)s;
%(off)s;
postln("rig-probe reload " ++ (OSCdef.all[\\voiceOn].func === newF));
// killed with no load: the OSCdef still the one wrapped, put back once
%(on)s;
%(on)s;
%(off)s;
postln("rig-probe kept " ++ (OSCdef.all[\\voiceOn].func === newF));
0.exit;
)
""" % {"on": on, "off": off}
        with tempfile.TemporaryDirectory() as scratch:
            path = os.path.join(scratch, "trace_reload.scd")
            Path(path).write_text(program, encoding="utf-8")
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
                probe.bind(("127.0.0.1", 0))
                port = probe.getsockname()[1]
            done = subprocess.run(["sclang", "-u", str(port), path], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                  env=dict(os.environ, QT_QPA_PLATFORM="offscreen"), cwd=scratch, timeout=120)
        lines = [line for line in done.stdout.decode("utf-8", "replace").splitlines()
                 if line.startswith(("rig-probe", "rig-trace", "ERROR"))]
        self.assertIn("rig-probe reload true", lines, lines)
        self.assertIn("rig-probe kept true", lines, lines)
        self.assertFalse([line for line in lines if line.startswith("ERROR")], lines)

    @unittest.skipUnless(shutil.which("sclang"), "no sclang on PATH")
    def test_an_older_trace_s_bare_function_refuses_the_trace_and_wraps_nothing(self):
        # #1797 review: an older rig stored a bare function, with no OSCdef to
        # say whether the live function is its wrapper: refused, never wrapped again
        from pathlib import Path
        import socket
        import subprocess
        on, off = trace1391.SC_TRACE_ON, trace1391.SC_TRACE_OFF
        program = """(
var oldF = { arg msg; "rig-probe old".postln }, wrapper = { arg msg; "rig-probe wrapper".postln };
OSCdef(\\voiceOn, wrapper, '/command/voiceOn');
~rigTraceWrapped = IdentityDictionary.new; ~rigTraceWrapped[\\voiceOn] = oldF;
%(on)s;
postln("rig-probe untouched " ++ (OSCdef.all[\\voiceOn].func === wrapper) ++ " " ++ ((~rigTraceWrapped !? { ~rigTraceWrapped[\\voiceOn] }) === oldF));
%(off)s;
postln("rig-probe kept " ++ (OSCdef.all[\\voiceOn].func === wrapper) ++ " " ++ ((~rigTraceWrapped !? { ~rigTraceWrapped[\\voiceOn] }) === oldF));
0.exit;
)
""" % {"on": on, "off": off}
        with tempfile.TemporaryDirectory() as scratch:
            path = os.path.join(scratch, "trace_older.scd")
            Path(path).write_text(program, encoding="utf-8")
            with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
                probe.bind(("127.0.0.1", 0))
                port = probe.getsockname()[1]
            done = subprocess.run(["sclang", "-u", str(port), path], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                  env=dict(os.environ, QT_QPA_PLATFORM="offscreen"), cwd=scratch, timeout=120)
        lines = [line for line in done.stdout.decode("utf-8", "replace").splitlines()
                 if line.startswith(("rig-probe", "rig-trace", "ERROR"))]
        self.assertIn("rig-trace refused: an older trace", lines, lines)
        self.assertIn("rig-probe untouched true true", lines, lines)
        self.assertIn("rig-probe kept true true", lines, lines)
        self.assertFalse([line for line in lines if line.startswith("ERROR")], lines)

    def test_the_open_control_sends_6000_commands_in_one_window_on_the_token_bucket(self):
        from unittest.mock import Mock, patch

        program = """
local sent, now = 0, 1
util = {time = function() return now end}
local S = {constants = dofile("lib/constants.lua"), lib = {clocks = {run = function() return {} end}},
           register_start = function() end, register_cleanup = function() end}
local gate = dofile("lib/engine_gate.lua")(S)
S.lib.engine_gate = gate
rig = {state = function() return S end}
engine = {commands = {setMasterDrift = {func = function() sent = sent + 1 end}}}
gate.install()
engine.commands.setMasterDrift.func(0) -- initialize the balance at the paced setting
%s
now = now + 0.02
for i = 1, 6000 do engine.commands.setMasterDrift.func(0) end
print("sent " .. sent .. ", waiting " .. gate.waiting())
"""
        rig = Mock()
        programs = []

        def lua(chunk, wait, until):
            code, output = self.run_lua(program % chunk)
            self.assertEqual(code, 0, output)
            programs.append(output)
            return output

        rig.device.lua.side_effect = lua
        with patch.object(time, "sleep"):
            section1391.gate_settings(rig, window=100000, checks=False)
        self.assertIn("sent 6001, waiting 0", programs[0])

    def test_raw_loss_varies_refill_at_a_fixed_burst_and_keeps_explicit_window_sweeps(self):
        from unittest.mock import patch

        rig = self.gate_device()
        with patch.object(section1391, "events_run", return_value=[]), \
                patch.object(section1391, "repairs", return_value=0), patch.object(section1391, "judgment"), \
                patch.object(time, "sleep"):
            for arguments, values in (((), [(100, 30), (100, 40), (100, 50)]),
                                      (("100", "30,40,50"), [(100, 30), (100, 40), (100, 50)]),
                                      (("100,50,25",), [(100, 47), (50, 47), (25, 47)])):
                with self.subTest(arguments=arguments):
                    section1391.raw_loss(rig, *arguments)
                    section, name, out = rig.save_json.call_args.args
                    self.assertEqual((section, name), ("1391", "raw-loss"))
                    self.assertEqual([row["settings"] for row in out["windows"]],
                                     [{"window": window, "refill": refill, "checks": False}
                                      for window, refill in values])

    def test_socket_trace_records_actual_settings_including_the_open_control(self):
        from unittest.mock import patch

        for arguments, values in ((("switches", "100", "off", "30,40,50"), [(100, 30), (100, 40), (100, 45)]),
                                  (("proof", "100000", "off"), [(100000, 100000)]),
                                  (("switches", "100000,100", "off"), [(100000, 100000), (100, 47)])):
            rig = self.gate_device(clamp_refill=True)
            rig.out = "/evidence"
            rig.device.sc.return_value = ""
            rig.device.lua_value.return_value = "0"
            with patch.object(trace1391, "capture_start", return_value=(None, {})), \
                    patch.object(trace1391, "capture_finish", return_value={}), \
                    patch.object(trace1391, "sc_dump", return_value="/evidence/trace.txt"), \
                    patch.object(trace1391, "summary_text", return_value="trace"), \
                    patch.object(trace1391, "summarize", return_value={}), \
                    patch.object(trace1391, "run_event"), patch.object(section17, "drops", return_value={"DF20": 0}), \
                    patch.object(time, "sleep"):
                trace1391.socket_trace(rig, *arguments)
            out = rig.save_json.call_args.args[2]
            self.assertEqual([row["settings"] for row in out["traces"]],
                             [{"window": window, "refill": refill, "checks": False} for window, refill in values])
            self.assertEqual(section1391.gate_settings(rig), {"window": 85, "refill": 47, "checks": True})

    def proof(self, paced_sc=600, unpaced_sc=3301, gate_lost=2699, df20=2699,
              paced_settings=None, unpaced_settings=None):
        return {"paced": {"command": "setMasterDrift", "n": 600,
                          "settings": paced_settings or {"window": 100, "refill": 40, "checks": True},
                          "counts": {"lua_sent": 601, "sclang_received": 600 + (paced_sc == 600),
                                     "lua_names": {"setMasterDrift": 600, "checkCommands": 1},
                                     "sclang_names": {"setMasterDrift": paced_sc, "checkCommands": 1}}},
                "unpaced": {"command": "setMasterDrift", "n": 6000,
                            "settings": unpaced_settings or {"window": 100000, "refill": 100000, "checks": False},
                            "counts": {"lua_sent": 6000, "sclang_received": unpaced_sc,
                                       "lua_names": {"setMasterDrift": 6000},
                                       "sclang_names": {"setMasterDrift": unpaced_sc}},
                            "gate_lost": gate_lost, "df20_rise": df20}}

    def test_the_counts_are_proven_on_a_known_burst_and_a_lossy_one(self):
        ok, text = judge.count_proof(self.proof())
        self.assertTrue(ok, text)
        self.assertIn("2699", text)
        self.assertFalse(judge.count_proof(self.proof(paced_sc=599))[0])  # a paced burst miscounted
        self.assertFalse(judge.count_proof(self.proof(unpaced_sc=6000, gate_lost=0, df20=0))[0])  # nothing lost: no proof
        self.assertFalse(judge.count_proof(self.proof(unpaced_sc=6001, gate_lost=-1, df20=0))[0])
        self.assertFalse(judge.count_proof(self.proof(gate_lost=2650))[0])  # the engine's own count disagrees
        self.assertFalse(judge.count_proof(self.proof(df20=10))[0])  # the socket dropped fewer than were lost
        self.assertFalse(judge.count_proof(None)[0])

    def raw_voices(self, wrong, count):
        mine, theirs = self.voice_rows()
        for mismatch in wrong:
            theirs[mismatch["voice"]-1][mismatch["field"]] = mismatch["engine"]
        return [[mine, theirs] for _ in range(count)]

    def event(self, name, lost=0, repairs=0, mismatches=()):
        return {"event": name, "lua_sent": 500, "sclang_received": 500 - lost, "repairs": repairs,
                "mismatches": list(mismatches), "reads": self.raw_voices(mismatches, 3), "result": self.workload(name), "seconds": 1.0,
                "lua_names": {"setGrainParam": 500}, "sclang_names": {"setGrainParam": 500 - lost}}

    def gated(self, **changes):
        events = [self.event(name) for name in judge.GATE_EVENTS]
        for name, change in changes.items():
            events = [self.event(e["event"], **change) if e["event"] == name else e for e in events]
        return {"settings": {"window": 100, "refill": 40, "checks": True}, "events": events}

    def unpaced(self, lost=300, repairs=4, mismatches_3s=()):
        rows = []
        for label in ("set load (cuts)", "fast source switches", "all seven at once"):
            rows.append(dict(self.event(label, lost=lost, repairs=repairs), reads_3s=self.raw_voices(mismatches_3s, 3),
                             drain_observed=[1, 1.01], read_times_3s=[[3.50, 3.51], [4.02, 4.03], [4.52, 4.53]]))
        return {"settings": {"window": 100000, "refill": 100000, "checks": True}, "events": rows}

    def test_a_step_replaces_a_hand_override_on_1391_only_when_its_file_is_judged(self):
        # review of #1800: raw_loss and recall_lateness measure files #1391 tells and never judges, so the
        # verdict they write rests on files they did not measure: a rejudge, which keeps a hand override
        import inspect
        from pathlib import Path
        from unittest.mock import patch
        from rig import Rig
        with tempfile.TemporaryDirectory() as folder:
            rig = Rig("offline.invalid", folder)
            rig.write_json_atomic("expected.json", {"commit": "bbbbbbbb"})
            for name, out in (("count-proof", self.proof()), ("unpaced", self.unpaced()), ("gated", self.gated())):
                rig.save_json("1391", name, out)
            rig.verdict("#1391", judge.FAILED, "heard commands lost at the device", "1391/gated.json",
                        override="judged at the device")
            typed = rig.read_json("verdicts.json", {})["#1391"]
            with patch.object(norns, "require_window"), patch.object(section1391, "with_counting"):
                section1391.raw_loss(rig)
            self.assertEqual(rig.read_json("verdicts.json", {})["#1391"], typed)
            rig.save_json("1391", "lateness", {"bursts": [], "text": "stand-in"})
            section1391.judgment(rig, live=("step recall_lateness", "1391/lateness.json"))
            self.assertEqual(rig.read_json("verdicts.json", {})["#1391"], typed)
            log = Path(rig.log_path).read_text()
            for step in ("raw_loss", "recall_lateness"):
                self.assertIn("step %s #1391: a hand override (judged at the device): left as it is" % step, log)
            # a step whose file the verdict is judged on replaces it
            rig.save_json("1391", "gated", self.gated())
            section1391.judgment(rig, live=("step gated", "1391/gated.json"))
            row = rig.read_json("verdicts.json", {})["#1391"]
            self.assertNotIn("override", row)
            self.assertEqual(row["verdict"], judge.PASSED)
        # each of the six steps names itself and the file it measured
        for step, name in (("count_proof", "count-proof"), ("gated", "gated"), ("raw_loss", "raw-loss"),
                           ("unpaced", "unpaced"), ("recall_lateness", "lateness"),
                           ("silent_voices", "silent-voices")):
            self.assertIn('judgment(rig, live=("step %s", "1391/%s.json"))' % (step, name),
                          inspect.getsource(getattr(section1391, step)), step)

    def test_paced_collection_keeps_counted_loss_when_df20_is_unread(self):
        from contextlib import ExitStack
        from unittest.mock import Mock, patch
        import rejudge
        from rig import Rig

        def socket_reply(value):
            if isinstance(value, (norns.RigError, str)):
                return value
            return "0100007F:DF16 0\n" + ("0100007F:DF20 %d\n" % value if value is not None else "")

        label = "set load (cuts)"
        timeout = norns.RigError("socket read timed out")
        for before, after, rise, qualified in ((0, 3, 3, True), (None, 3, None, True),
                                               (2, None, None, True), (None, None, None, True),
                                               (timeout, 3, None, True), (2, timeout, None, True),
                                               ("unreadable row", 3, None, True), (None, None, None, False)):
            with self.subTest(before=before, after=after, qualified=qualified), \
                    tempfile.TemporaryDirectory() as folder, ExitStack() as device:
                rig = Rig("offline.invalid", folder)
                rig.write_json_atomic("expected.json", {"commit": "bbbbbbbb"})
                rig.save_json("1391", "count-proof", self.proof())
                rig.save_json("1391", "unpaced", self.unpaced())
                settings = self.gated()["settings"]
                if qualified:
                    rig.save_json("1391", "gated", self.gated())
                    section1391.judgment(rig)
                    self.assertEqual(rig.read_json("verdicts.json", {})["#1391"]["verdict"], judge.PASSED)
                else:
                    settings["checks"] = False

                event = self.event(label, lost=2)
                counts = {key: event[key] for key in ("lua_sent", "sclang_received", "lua_names", "sclang_names")}
                rig.device = Mock()
                rig.device.ssh.side_effect = [socket_reply(before), socket_reply(after)]
                for method in ("listen", "quiet", "report"):
                    device.enter_context(patch.object(rig, method))
                device.enter_context(patch.object(section1391, "with_counting", lambda r, body: body(settings)))
                device.enter_context(patch.object(section1391, "repairs", return_value=0))
                device.enter_context(patch.object(section1391, "factory_workload", return_value=event["result"]))
                device.enter_context(patch.object(section1391, "read_voices", return_value=event["reads"]))
                device.enter_context(patch.object(section1391, "wait_drained", return_value=0))
                device.enter_context(patch.object(section17, "zero_counts"))
                device.enter_context(patch.object(section17, "read_counts", return_value=counts))
                device.enter_context(patch.object(time, "sleep"))
                section1391.gated(rig, label)

                saved, = rig.read_json("1391/gated.json", {})["events"]
                self.assertEqual(saved["df20_rise"], rise)
                self.assertEqual(saved["names_lost"], {"setGrainParam": 2})
                for replay in (False, True):
                    if replay:
                        rejudge.rejudge(Rig("offline.invalid", folder), only=["#1391"])
                    row = rig.read_json("verdicts.json", {})["#1391"]
                    self.assertEqual(row["verdict"], judge.FAILED if qualified else judge.NOT_YET, row["what"])
                    if qualified:
                        self.assertIn("2 commands lost", row["what"])
                        self.assertIn("DF20 +3" if rise is not None else "DF20 unread", row["what"])

    def test_repair_deadline_exposes_late_recovery_and_requires_an_early_confirmation(self):
        wrong = {"voice": 7, "field": "running", "lua": 1, "engine": 0}
        opened = self.unpaced()
        event = opened["events"][0]
        event["reads_3s"][1] = self.raw_voices([wrong], 1)[0]
        verdict, why = judge.gate_1391(self.proof(), self.gated(), opened)
        self.assertEqual(verdict, judge.FAILED, why)
        self.assertIn("voice 7", why)
        self.assertIn("later matched", why)
        event["read_times_3s"][1] = [4.001, 4.03]
        self.assertEqual(judge.gate_1391(self.proof(), self.gated(), opened)[0], judge.NOT_YET)
        event["reads_3s"][1] = ([], [])
        self.assertEqual(judge.gate_1391(self.proof(), self.gated(), opened)[0], judge.NOT_YET)
        event["reads_3s"] = self.raw_voices([], 3)
        for bounds in ([[4.005, 4.012], [4.02, 4.03], [4.52, 4.53]], [], [[3.5,3.51],[3.4,3.41],[4.52,4.53]]):
            event["read_times_3s"] = bounds
            self.assertEqual(judge.gate_1391(self.proof(), self.gated(), opened)[0], judge.NOT_YET)
        opened = self.unpaced()
        opened["events"].pop()
        self.assertEqual(judge.gate_1391(self.proof(), self.gated(), opened)[0], judge.NOT_YET)

    def test_first_empty_poll_cannot_date_a_queue_that_drained_during_the_action(self):
        from unittest.mock import Mock, patch
        import section17
        now = [0.0]
        clock = Mock()
        clock.monotonic.side_effect = clock.time.side_effect = lambda: now[0]
        clock.sleep.side_effect = lambda delay: now.__setitem__(0, now[0] + delay)
        rig = Mock()
        rig.device.lua.side_effect = lambda code, **kwargs: re.search(r'print\("(rig-zeroed [0-9a-f]{32})"\)', code)[1]
        rig.device.lua_value.return_value = "0"
        wrong = [{"voice": 7, "field": "running", "lua": 1, "engine": 0}]

        def action():
            clock.sleep(1.5)  # the last simultaneous switch drained before its dwell
            return self.workload("all seven at once")

        with patch.object(section1391, "time", clock), patch.object(section1391, "repairs", side_effect=[0, 1]), \
                patch.object(section17, "drops", return_value={"DF20": 0}), \
                patch.object(section17, "read_counts", return_value=self.event("all seven at once")), \
                patch.object(section1391, "read_voices",
                             side_effect=lambda rig, reads=3, gap=1: self.raw_voices(wrong if now[0] < 3.6 else [], reads)):
            row = section1391.counted_event(rig, "all seven at once", action, repair_read=True)
        self.assertEqual(row["drain_observed"], [0.0, 1.5])
        self.assertNotEqual(judge.gate_deadline(row)[0], judge.PASSED)

    def test_gate_needs_each_actual_workload_even_when_background_counts_balance(self):
        import copy
        for label in judge.GATE_EVENTS:
            paced = self.gated()
            row = next(e for e in paced["events"] if e["event"] == label)
            row["result"] = 1.5
            self.assertEqual(judge.gate_1391(self.proof(), paced, self.unpaced())[0], judge.NOT_YET, label)
            if label.startswith("set load"):
                for key, value in (("accepted", False), ("loaded_sets", ["other"]), ("scene", {"scene": "1", "name": "wrong"}),
                                   ("scene", {"scene": "2", "name": "opening"})):
                    result = self.workload(label)
                    result[key] = value
                    row["result"] = result
                    self.assertEqual(judge.gate_1391(self.proof(), paced, self.unpaced())[0], judge.NOT_YET)
            else:
                for key in ("completed", "source_history"):
                    result = copy.deepcopy(self.workload(label))
                    if key == "completed":
                        result[key] = []
                    else:
                        result[key][7].pop()
                    row["result"] = result
                    self.assertEqual(judge.gate_1391(self.proof(), paced, self.unpaced())[0], judge.NOT_YET)

    def test_switch_workload_requires_a_fresh_watcher_before_dispatch(self):
        from unittest.mock import Mock, patch
        for reply in ("", "ERROR: retained watch", "irrelevant rig-source-watch-on"):
            rig = Mock()
            rig.device.sc.side_effect = [reply, "rig-source-off"]
            with patch.object(section1391.time, "sleep"):
                result = section1391.switch_workload(rig, True)
            rig.device.lua.assert_not_called()
            self.assertFalse(judge.gate_workload(dict(event="fast source switches", result=result)))
        row = self.event("fast source switches")
        row["result"].pop("watch_armed")
        self.assertFalse(judge.gate_workload(row))

    def test_timed_fast_switches_brackets_the_actual_final_dispatch_and_closes_interrupted_clocks(self):
        from unittest.mock import Mock, patch
        rig, times = Mock(), []
        now = [10.0]
        clock = Mock()
        clock.monotonic.side_effect = lambda: now[0]
        clock.sleep.side_effect = lambda delay: now.__setitem__(0, now[0] + delay)
        rig.device.lua.side_effect = ["rig-switch-clock-started", "rig-switch-clock-closed"]
        rig.device.lua_value.side_effect = ["false", "true"]
        with patch.object(section1391, "time", clock):
            self.assertEqual(section1391.timed_fast_switches(rig, times), [70])
        self.assertGreater(times[-1], 19)
        start, stop = [call.args[0] for call in rig.device.lua.call_args_list]
        lua = """
rig = {}; local worker, n, cancelled = nil, 0, 0
clock = {run=function(f) worker=f; return 12 end, sleep=function() end,
         cancel=function(id) assert(id==12); cancelled=cancelled+1 end}
params = {set=function() n=n+1 end}
local function run(s) assert(load(s))() end
run(%r); assert(not rig.gate_switch_run.done); worker(); assert(rig.gate_switch_run.done and n==77)
run(%r); assert(rig.gate_switch_run==nil and cancelled==0)
run(%r); run(%r); assert(rig.gate_switch_run==nil and cancelled==1)
""" % (start, stop, start, stop)
        status, output = self.run_lua(lua)
        self.assertEqual(status, 0, output)

    def workload(self, label):
        if label.startswith("set load"):
            key = label[10:-1]
            return dict(accepted=True, completed=True, loaded_sets=[key],
                        scene={"scene": "1", "name": "opening"}, first_scene="opening")
        fast = label == "fast source switches"
        sequence = [0,1,9,11,0,1,9,11,0,1,0] if fast else [0,1,11,0]
        return dict(watch_armed=True, start_voices=self.raw_voices([], 1), completed=[70] if fast else [2, 12, 1],
                    source_history={v: [[source, .2, i, i, 1, int(source == 0)] for i, source in enumerate(sequence)]
                                    for v in range(1, 8)})

    def test_switch_workloads_replay_running_voices_across_the_switches(self):
        from unittest.mock import Mock, patch
        from rig import Rig
        import rejudge
        for fast, label in ((True, "fast source switches"), (False, "all seven at once")):
            for active in (0, 1):
                with self.subTest(label=label, active=active), tempfile.TemporaryDirectory() as folder:
                    rig = Rig("offline.invalid", folder)
                    rig.device = Mock()
                    history = self.workload(label)["source_history"]
                    if not active:
                        for rows in history.values():
                            for entry in rows:
                                entry[4:] = [0, 0]
                    changed = False
                    read_nodes = False

                    def lua(chunk, wait, until):
                        nonlocal changed
                        if until == "rig-voices-lua":
                            self.assertFalse(changed)
                            return "rig-voices-lua " + " ".join(["0,0,%d" % active] * 7)
                        if until in ("rig: switches done", "rig-at-once"):
                            changed = True
                            return until if fast else "rig-at-once 7"
                        return until

                    def sc(chunk, wait, until):
                        nonlocal read_nodes
                        if until == "rig-source-watch-on":
                            read_nodes = chunk == section7.source_watch(include_nodes=True)
                        if until == "rig-voices-sc":
                            self.assertFalse(changed)
                            return "rig-voices-sc " + " ".join(["0,0,%d,%d" % (active, active)] * 7)
                        if until == "rig-source-history-end":
                            self.assertTrue(changed)
                            width = 6 if read_nodes else 4
                            rows = ["rig-source-row %d %s" % (v, ",".join(":".join(map(str, r[:width])) for r in entries))
                                    for v, entries in history.items()]
                            return "\n".join(rows + [until])
                        return until

                    rig.device.lua.side_effect = lua
                    rig.device.sc.side_effect = sc
                    with patch.object(rig, "report"), patch.object(section1391.time, "sleep"):
                        result = section1391.switch_workload(rig, fast)
                    self.assertEqual(result["source_history"], {str(v): rows for v, rows in history.items()})
                    paced = self.gated()
                    event = next(e for e in paced["events"] if e["event"] == label)
                    event["result"] = result
                    for mine, theirs in event["reads"]:
                        for a, b in zip(mine, theirs):
                            a["running"] = b["running"] = b["voice_synth"] = active
                    for name, data in (("gated", paced), ("count-proof", self.proof()), ("unpaced", self.unpaced())):
                        rig.save_json("1391", name, data, run={"commit": "aaaa", "date": "2026-12-03 10:00"})
                    rejudge.rejudge(rig, only=["#1391"])
                    row = rig.read_json("verdicts.json", {})["#1391"]
                    self.assertEqual(row["verdict"], judge.PASSED if active else judge.NOT_YET, row["what"])
                    saved = rig.read_json("1391/gated.json", {})["events"]
                    self.assertEqual(next(e for e in saved if e["event"] == label)["result"]["start_voices"],
                                     event["reads"][:1])

    def test_switch_setup_and_settled_reads_require_all_seven_active_on_their_synths(self):
        for label in judge.GATE_SWITCH_EVENTS:
            for which in ("gated", "unpaced"):
                for when, field in (("start", "missing"), ("start", "source"), ("start", "running"),
                                    ("start", "voice_synth"), ("settled", "running")):
                    with self.subTest(label=label, which=which, when=when, field=field):
                        paced, opened = self.gated(), self.unpaced()
                        row = next(e for e in (paced if which == "gated" else opened)["events"] if e["event"] == label)
                        if field == "missing":
                            del row["result"]["start_voices"]
                        else:
                            reads = row["result"]["start_voices"] if when == "start" else row["reads"]
                            mine, theirs = self.voice_rows()
                            reads[-1] = [mine, theirs]
                            if field == "source":
                                mine[-1]["source"] = theirs[-1]["source"] = 1
                                theirs[-1]["voice_synth"] = 0
                            elif field == "running":
                                mine[-1]["running"] = theirs[-1]["running"] = theirs[-1]["voice_synth"] = 0
                            else:
                                theirs[-1]["voice_synth"] = 0
                        verdict, what = judge.gate_1391(self.proof(), paced, opened)
                        self.assertEqual(verdict, judge.NOT_YET, what)

    def test_running_endpoints_do_not_qualify_a_stopped_or_unobserved_switch(self):
        for name in judge.GATE_SWITCH_EVENTS:
            for which in ("gated", "unpaced"):
                for observed in ([1, .2, 2, 2, 0, 0], [1, .2, 2, 2, 1, 1], [1, .2, 2, 2]):
                    with self.subTest(name=name, which=which, observed=observed):
                        paced, opened = self.gated(), self.unpaced()
                        row = next(e for e in (paced if which == "gated" else opened)["events"] if e["event"] == name)
                        row["result"]["source_history"][7][1] = observed
                        self.assertFalse(judge.gate_workload(row, applied=which == "gated"))
                        verdict, why = judge.gate_1391(self.proof(), paced, opened)
                        self.assertEqual(verdict, judge.NOT_YET, why)

    def test_unpaced_switches_must_reach_a_requested_new_source_on_every_running_voice(self):
        for label in judge.GATE_SWITCH_EVENTS:
            for coverage, want in (("none", judge.NOT_YET), ("six", judge.NOT_YET), ("unrequested", judge.NOT_YET),
                                   ("extra change", judge.NOT_YET), ("repeated sequence", judge.NOT_YET),
                                   ("partial delivery", judge.PASSED)):
                with self.subTest(label=label, coverage=coverage):
                    opened = self.unpaced(lost=0, repairs=0)
                    # A separate measured set-load loss already exercises the global repair control.
                    opened["events"][0].update(self.event("set load (cuts)", lost=3, repairs=1))
                    event = next(e for e in opened["events"] if e["event"] == label)
                    if coverage == "partial delivery":
                        event.update(self.event(label, lost=1, repairs=1))
                    for voice, rows in event["result"]["source_history"].items():
                        # The opening synth, one applied buffer change, and the return.
                        rows[:] = [rows[0], rows[1], rows[-1]]
                        if coverage == "none" or (voice == 7 and coverage == "six"):
                            rows[:] = rows[:1]
                        elif voice == 7 and coverage == "unrequested":
                            rows[1][0] = 8
                        elif voice == 7 and coverage == "extra change":
                            rows.insert(2, [8, .2, 2, 2, 1, 0])
                        elif voice == 7 and coverage == "repeated sequence":
                            rows.extend([rows[1], rows[-1]] * 3)
                    verdict, why = judge.gate_1391(self.proof(), self.gated(), opened)
                    self.assertEqual(verdict, want, why)
                    self.assertIn("%d commands lost" % (4 if coverage == "partial delivery" else 3), why)

    def test_unpaced_switch_recovery_needs_the_running_voices_at_the_deadline(self):
        for label in judge.GATE_SWITCH_EVENTS:
            opened = self.unpaced()
            event = next(e for e in opened["events"] if e["event"] == label)
            mine, theirs = self.voice_rows()
            mine[-1]["running"] = theirs[-1]["running"] = theirs[-1]["voice_synth"] = 0
            event["reads_3s"][1] = [mine, theirs]
            verdict, why = judge.gate_1391(self.proof(), self.gated(), opened)
            self.assertEqual(verdict, judge.NOT_YET, why)

    def test_unqualified_switch_keeps_independent_losses_and_repair_failures(self):
        for label in judge.GATE_SWITCH_EVENTS:
            paced = self.gated(**{label: {"lost": 2}})
            row = next(e for e in paced["events"] if e["event"] == label)
            del row["result"]["start_voices"]
            verdict, what = judge.gate_1391(self.proof(), paced, self.unpaced())
            self.assertEqual(verdict, judge.FAILED, what)
            self.assertIn("2 commands lost", what)
            opened = self.unpaced()
            row = next(e for e in opened["events"] if e["event"] == label)
            del row["result"]["start_voices"]
            row["reads_3s"][1] = self.raw_voices([{"voice": 7, "field": "running", "engine": 0}], 1)[0]
            verdict, what = judge.gate_1391(self.proof(), self.gated(), opened)
            self.assertEqual(verdict, judge.FAILED, what)
            self.assertIn("voice 7", what)
            self.assertIn("900 commands lost", what)

    def test_targeted_event_keeps_a_proven_loss_with_other_workloads_missing(self):
        paced = self.gated(**{"set load (cuts)": {"lost": 2}})
        paced["events"] = paced["events"][:1]
        verdict, why = judge.gate_1391(self.proof(), paced, self.unpaced())
        self.assertEqual(verdict, judge.FAILED, why)
        self.assertIn("2 commands lost", why)
        self.assertIn("not run", why)
        paced["events"][0]["sclang_received"] += 2
        self.assertEqual(judge.gate_1391(self.proof(), paced, self.unpaced())[0], judge.NOT_YET)

    def test_repeated_gate_trials_keep_the_loss_in_either_order_and_count_every_trial(self):
        for first in (True, False):
            gate = self.gated()
            failed = self.event("set load (cuts)", lost=2)
            gate["events"].insert(0 if first else len(gate["events"]), failed)
            verdict, text = judge.gate_1391(self.proof(), gate, self.unpaced())
            self.assertEqual(verdict, judge.FAILED, text)
            self.assertIn("2 of 500 lost", text)
        gate = self.gated()
        gate["events"].append(self.event("set load (cuts)"))
        verdict, text = judge.gate_1391(self.proof(), gate, self.unpaced())
        self.assertEqual(verdict, judge.PASSED, text)
        self.assertIn("5 trials", text)
        self.assertIn("2500 commands", text)

    def test_1391_passes_with_nothing_lost_no_repair_and_the_engine_s_voices_lua_s(self):
        verdict, what = judge.gate_1391(self.proof(), self.gated(), self.unpaced())
        self.assertEqual(verdict, judge.PASSED, what)

    def test_1391_fails_on_a_loss_a_repair_or_a_differing_voice_with_the_gate_on(self):
        wrong = {"voice": 3, "field": "source", "lua": 0, "engine": 1}
        for change in ({"lost": 2}, {"repairs": 1}, {"mismatches": [wrong]}):
            verdict, what = judge.gate_1391(self.proof(), self.gated(**{"set load (cuts)": change}), self.unpaced())
            self.assertEqual(verdict, judge.FAILED, (change, what))

    def silent(self, unseen=(), differing=()):
        wrong = [{"voice": v, "field": "running", "lua": 1, "engine": 0} for v in sorted(set(unseen) | set(differing))]
        return {"window": 100000, "settings": {"window": 100000, "refill": 100000, "checks": True},
                "trials": [{"gaps": [0, 0, 0, 20, 30, 40, 50, 0, 0], "repairs": 2,
                                              "mismatches": wrong, "reads": self.raw_voices(wrong, 3), "unseen": list(unseen)}]}

    def test_1391_fails_on_a_voice_the_check_cannot_see_and_tells_every_part_when_it_fails(self):
        raw = {"windows": [{"window": 50, "events": [self.event("set load (cuts)", lost=3)]}]}
        lateness = {"text": "the latest hit 108 ms"}
        self.assertEqual(judge.gate_1391(self.proof(), self.gated(), self.unpaced(), silent=self.silent())[0],
                         judge.PASSED)
        verdict, what = judge.gate_1391(self.proof(), self.gated(), self.unpaced(), raw=raw, lateness=lateness,
                                        silent=self.silent(unseen=[2]))
        self.assertEqual(verdict, judge.FAILED, what)
        self.assertIn("voice 2", what)
        # a voice that lost commands and was repaired, still differing after the settle, fails too
        verdict, what = judge.gate_1391(self.proof(), self.gated(), self.unpaced(), silent=self.silent(differing=[5]))
        self.assertEqual(verdict, judge.FAILED, what)
        self.assertIn("voice 5", what)
        verdict, what = judge.gate_1391(self.proof(), self.gated(**{"set load (cuts)": {"lost": 2}}), self.unpaced(),
                                        raw=raw, lateness=lateness)
        self.assertEqual(verdict, judge.FAILED)
        for told in ("108 ms", "at 50 a window", "unpaced:"):
            self.assertIn(told, what)

    def test_1391_is_not_yet_unless_each_run_recorded_the_settings_it_was_to_run_at(self):
        # the gated run at the gate's own settings (window 100, checks on); the proof's paced burst there too,
        # its lossy burst with the window opened and the checks off
        for settings in (None, {"window": 50, "checks": True}, {"window": 100, "checks": False}):
            gated = self.gated()
            if settings is None:
                del gated["settings"]
            else:
                gated["settings"] = settings
            verdict, what = judge.gate_1391(self.proof(), gated, self.unpaced())
            self.assertEqual(verdict, judge.NOT_YET, (settings, what))
            self.assertIn("settings", what)
        # the unpaced run with the window opened and the checks on (they make the repairs)
        for settings in (None, {"window": 100, "refill": 40, "checks": True}, {"window": 100000, "refill": 100000, "checks": False}):
            unpaced = self.unpaced()
            if settings is None:
                del unpaced["settings"]
            else:
                unpaced["settings"] = settings
            verdict, what = judge.gate_1391(self.proof(), self.gated(), unpaced)
            self.assertEqual(verdict, judge.NOT_YET, (settings, what))
            self.assertIn("the unpaced run", what)
        for change in ({"paced_settings": {"window": 100000, "refill": 100000, "checks": True}},
                       {"unpaced_settings": {"window": 100000, "refill": 100000, "checks": True}}):
            self.assertFalse(judge.count_proof(self.proof(**change))[0], change)
        bare = self.proof()
        del bare["paced"]["settings"]
        ok, text = judge.count_proof(bare)
        self.assertFalse(ok)
        self.assertIn("settings not recorded", text)

    def test_a_missing_or_wrong_refill_withholds_the_new_gate_verdict(self):
        for target, refills in (("gated", (None, 30, 50)), ("paced", (None, 50)),
                                ("lossy", (None, 40)), ("unpaced", (None, 40))):
            for refill in refills:
                with self.subTest(target=target, refill=refill):
                    proof, gated, unpaced = self.proof(), self.gated(), self.unpaced()
                    settings = {"gated": gated, "paced": proof["paced"], "lossy": proof["unpaced"],
                                "unpaced": unpaced}[target]["settings"]
                    if refill is None:
                        del settings["refill"]
                    else:
                        settings["refill"] = refill
                    verdict, what = judge.gate_1391(proof, gated, unpaced)
                    self.assertEqual(verdict, judge.NOT_YET, what)
                    self.assertIn("refill", what)

    def test_missing_event_measurements_withhold_the_new_gate_verdict(self):
        for target, field in (("gated", "repairs"), ("gated", "reads"), ("gated", "sclang_received"),
                              ("unpaced", "reads_3s"), ("unpaced", "repairs")):
            with self.subTest(target=target, field=field):
                gated, unpaced = self.gated(), self.unpaced()
                del (gated if target == "gated" else unpaced)["events"][0][field]
                self.assertEqual(judge.gate_1391(self.proof(), gated, unpaced)[0], judge.NOT_YET)

    def test_an_unread_silent_voice_trial_cannot_confirm_or_fail_the_gate(self):
        silent = self.silent()
        silent["trials"][0]["reads"] = []
        silent["trials"][0]["mismatches"] = section1391.voice_mismatches([])
        verdict, what = judge.gate_1391(self.proof(), self.gated(), self.unpaced(), silent=silent)
        self.assertEqual(verdict, judge.NOT_YET, what)

    def test_1391_does_not_confirm_a_new_gate_on_evidence_from_another_commit(self):
        import rig as rigmod

        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("device.invalid", folder)
            old, new = {"commit": "78f4c3a5", "date": "2026-12-02 01:00"}, {
                "commit": "10e05e08", "date": "2026-12-03 02:00"}
            rig.save_json("1391", "count-proof", self.proof(), run=old)
            rig.save_json("1391", "gated", self.gated(), run=new)
            rig.save_json("1391", "unpaced", self.unpaced(), run=new)
            section1391.judgment(rig)
            verdict = rig.read_json("verdicts.json", {})["#1391"]
            self.assertEqual(verdict["verdict"], judge.NOT_YET, verdict["what"])
            self.assertEqual(verdict["commit"], "10e05e08, 78f4c3a5")
            rig.save_json("1391", "count-proof", self.proof(), run=new)
            rig.save_json("1391", "silent-voices", self.silent(differing=[2]), run=old)
            section1391.judgment(rig)
            verdict = rig.read_json("verdicts.json", {})["#1391"]
            self.assertEqual(verdict["verdict"], judge.PASSED, verdict["what"])
            self.assertEqual(verdict["commit"], "10e05e08")
            runs = rig.read_json("runs.json", {})
            self.assertEqual([v["commit"] for k, v in runs.items() if k.startswith("1391/count-proof-")], ["78f4c3a5"])

    def test_another_commit_cannot_erase_an_archived_silent_voice_failure(self):
        import rejudge
        import rig as rigmod

        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("device.invalid", folder)
            rig.device = None
            first = {"commit": "78f4c3a5", "date": "2026-12-02 01:00"}
            second = {"commit": "10e05e08", "date": "2026-12-03 02:00"}

            def read_verdict():
                self.assertIn("#1391", rejudge.rejudge(rig, only=["#1391"]))
                return rig.read_json("verdicts.json", {})["#1391"]

            rig.save_json("1391", "count-proof", self.proof(), run=first)
            rig.save_json("1391", "gated", self.gated(), run=first)
            rig.save_json("1391", "unpaced", self.unpaced(), run=first)
            rig.save_json("1391", "silent-voices", self.silent(differing=[2]), run=first)
            self.assertEqual(read_verdict()["verdict"], judge.FAILED)

            rig.save_json("1391", "silent-voices", self.silent(), run=second)
            archived = read_verdict()
            self.assertEqual(archived["verdict"], judge.FAILED, archived["what"])
            self.assertEqual(archived["commit"], "78f4c3a5")
            self.assertIn("voice 2", archived["what"])
            self.assertRegex(archived["evidence"], r"1391/silent-voices-\d{8}-\d{6}\.json")

            rig.save_json("1391", "count-proof", self.proof(), run=second)
            rig.save_json("1391", "gated", self.gated(), run=second)
            incomplete = self.unpaced()
            del incomplete["settings"]["refill"]
            rig.save_json("1391", "unpaced", incomplete, run=second)
            archived = read_verdict()
            self.assertEqual(archived["verdict"], judge.FAILED, archived["what"])
            self.assertEqual(archived["commit"], "78f4c3a5")
            for name in ("count-proof", "gated", "unpaced", "silent-voices"):
                self.assertRegex(archived["evidence"], r"1391/" + name + r"-\d{8}-\d{6}\.json")

            rig.save_json("1391", "unpaced", self.unpaced(), run=second)
            observed = read_verdict()
            self.assertEqual(observed["verdict"], judge.PASSED, observed["what"])
            self.assertEqual(observed["commit"], "10e05e08")

    def test_a_copy_keeps_the_latest_same_second_gate_archives_and_verdict(self):
        from pathlib import Path
        import rejudge
        import rig as rigmod

        with tempfile.TemporaryDirectory() as folder:
            source, copied = Path(folder, "source"), Path(folder, "copied")
            rig = rigmod.Rig("device.invalid", source)
            rig.device = None
            first = {"commit": "78f4c3a5", "date": "2026-12-02 01:00"}
            second = {"commit": "10e05e08", "date": "2026-12-03 02:00"}
            second_of_first_run = 1796173200
            rig.save_json("1391", "count-proof", self.proof(), run=first)
            rig.save_json("1391", "gated", self.gated(), run=first)
            rig.save_json("1391", "unpaced", self.unpaced(), run=first)

            def raw(refill):
                return {"windows": [{"window": 100, "settings": {"window": 100, "refill": refill, "checks": False},
                                     "events": [self.event("fast source switches")]}]}

            def read_verdict(trials):
                self.assertIn("#1391", rejudge.rejudge(trials, only=["#1391"]))
                return trials.read_json("verdicts.json", {})["#1391"]

            for sample in range(1, 11):
                # keep_earlier gives every displaced file one timestamp and
                # disambiguates later runs by their numeric collision suffix.
                last = sample == 10
                for name, data in (("silent-voices", self.silent(differing=[2] if last else [])),
                                   ("raw-loss", raw(40 if last else 30))):
                    path = rig.save_json("1391", name, data, run=first)
                    stamp = second_of_first_run * 10**9 + sample * 10**6
                    os.utime(path, ns=(stamp, stamp))
            current = read_verdict(rig)
            self.assertEqual(current["verdict"], judge.FAILED, current["what"])
            self.assertIn("refill 40", current["what"])
            self.assertIn("1391/silent-voices.json", current["evidence"])

            rig.save_json("1391", "silent-voices", self.silent(), run=second)
            rig.save_json("1391", "raw-loss", raw(50), run=second)
            original = read_verdict(rig)
            self.assertEqual(original["verdict"], judge.FAILED, original["what"])
            self.assertIn("refill 40", original["what"])
            self.assertRegex(original["evidence"], r"silent-voices-\d{8}-\d{6}-10\.json")
            self.assertRegex(original["evidence"], r"raw-loss-\d{8}-\d{6}-10\.json")

            (copied / "1391").mkdir(parents=True)
            files = sorted((source / "1391").glob("*.json"), key=lambda path: path.stat().st_mtime_ns, reverse=True)
            for index, path in enumerate(files):
                target = copied / path.relative_to(source)
                shutil.copyfile(path, target)
                stamp = (second_of_first_run + 86400 + index) * 10**9
                os.utime(target, ns=(stamp, stamp))
            shutil.copyfile(source / "runs.json", copied / "runs.json")
            other = rigmod.Rig("device.invalid", copied)
            other.device = None
            observed = read_verdict(other)
            self.assertEqual(observed, original)

    def test_raw_lateness_and_hook_cost_use_the_governing_commit_s_archived_readings(self):
        import rejudge
        import rig as rigmod

        with tempfile.TemporaryDirectory() as folder:
            rig = rigmod.Rig("device.invalid", folder)
            rig.device = None
            first = {"commit": "78f4c3a5", "date": "2026-12-02 01:00"}
            second = {"commit": "10e05e08", "date": "2026-12-03 02:00"}
            original_raw = {"windows": [{"window": 100, "settings": {"window": 100, "refill": 30, "checks": False},
                                         "events": [self.event("fast source switches", lost=3)]}]}
            another_raw = {"windows": [{"window": 100, "settings": {"window": 100, "refill": 50, "checks": True},
                                        "events": [self.event("fast source switches", lost=15)]}]}
            for name, original, replacement in (
                    ("raw-loss", original_raw, another_raw),
                    ("lateness", {"text": "the latest hit 108 ms"}, {"text": "the latest hit 25 ms"}),
                    ("hook-cost", self.hooks(), {"runs": [{"hooks": False, "engine_lost": 20}]})):
                rig.save_json("1391", name, original, run=first)
                rig.save_json("1391", name, replacement, run=second)
            rig.save_json("1391", "count-proof", self.proof(), run=first)
            rig.save_json("1391", "gated", self.gated(), run=first)
            rig.save_json("1391", "unpaced", self.unpaced(), run=first)
            self.assertIn("#1391", rejudge.rejudge(rig, only=["#1391"]))
            observed = rig.read_json("verdicts.json", {})["#1391"]
            self.assertEqual(observed["commit"], "78f4c3a5")
            for text in ("108 ms", "refill 30", "[43, 0, 25, 1, 36, 25] without the hooks"):
                self.assertIn(text, observed["what"])
            for text in ("25 ms", "refill 50", "[20] without the hooks"):
                self.assertNotIn(text, observed["what"])
            for name in ("raw-loss", "lateness", "hook-cost"):
                self.assertRegex(observed["evidence"], r"1391/" + name + r"-\d{8}-\d{6}\.json")

    def test_silent_voice_trials_with_partial_readings_remain_pending(self):
        for field in ("unseen", "gaps", "repairs"):
            with self.subTest(field=field):
                silent = self.silent()
                del silent["trials"][0][field]
                verdict, what = judge.gate_1391(self.proof(), self.gated(), self.unpaced(), silent=silent)
                self.assertEqual(verdict, judge.NOT_YET, what)
                self.assertIn(field, what)

    def test_raw_loss_reports_the_actual_checks_readback_per_trial(self):
        raw = {"windows": [
            {"window": 100, "settings": {"window": 100, "refill": 30, "checks": False},
             "events": [self.event("set load (cuts)", lost=0)]},
            {"window": 100, "settings": {"window": 100, "refill": 50, "checks": True},
             "events": [self.event("fast source switches", lost=8)]},
            {"window": 25, "events": [self.event("fast source switches", lost=0)]},
        ]}
        _, what = judge.gate_1391(self.proof(), self.gated(), self.unpaced(), raw=raw)
        self.assertIn("at 100 a window, refill 30, checks off", what)
        self.assertIn("at 100 a window, refill 50, checks on", what)
        self.assertIn("refill unrecorded, checks unrecorded", what)

    def hooks(self):
        runs = []
        for without, with_hooks in ((43, 4), (0, 29), (25, 20), (1, 34), (36, 25), (25, 0)):
            runs += [{"hooks": False, "engine_lost": without, "sent": 7000},
                     {"hooks": True, "engine_lost": with_hooks, "sent": 7000}]
        return {"runs": runs}

    def test_1391_tells_the_hooks_cost_and_a_set_load_s_time_against_the_unpaced(self):
        gated = self.gated()
        for event in gated["events"]:
            event.update(seconds=0.55, drained_s=0.01)
        unpaced = self.unpaced()
        unpaced["events"][0].update(seconds=0.56, drained_s=0.02)
        verdict, what = judge.gate_1391(self.proof(), gated, unpaced, hooks=self.hooks())
        self.assertEqual(verdict, judge.PASSED, what)
        self.assertIn("[43, 0, 25, 1, 36, 25] without the hooks", what)
        self.assertIn("[4, 29, 20, 34, 25, 0] with them", what)
        self.assertIn("set load (cuts) 0.55 s and 0.01 s draining with the gate, 0.56 s and 0.02 s with the "
                      "window opened", what)
        _, what = judge.gate_1391(self.proof(), self.gated(), self.unpaced())
        self.assertIn("the hooks' cost not measured", what)

    def test_1391_s_row_reads_the_hooks_cost_from_its_file(self):
        import rig as rigmod
        with tempfile.TemporaryDirectory() as folder:
            r = rigmod.Rig("device.invalid", folder, results_path=os.path.join(folder, "R.md"))
            run = {"commit": "10e05e08", "date": "2026-12-03 02:00"}
            r.save_json("1391", "count-proof", self.proof(), run=run)
            r.save_json("1391", "gated", self.gated(), run=run)
            r.save_json("1391", "unpaced", self.unpaced(), run=run)
            r.save_json("1391", "hook-cost", self.hooks(), run=run)
            section1391.judgment(r)
            entry = r.read_json("verdicts.json", {})["#1391"]
            self.assertIn("[43, 0, 25, 1, 36, 25] without the hooks", entry["what"])
            self.assertIn("1391/hook-cost.json", entry["evidence"])

    def test_1391_s_checks_off_figures_are_each_one_trial_with_the_run_to_run_spread(self):
        raw = {"windows": [{"window": w, "events": [self.event("fast source switches", lost=lost)]}
                           for w, lost in ((100, 54), (50, 0), (25, 0))]}
        _, what = judge.gate_1391(self.proof(), self.gated(), self.unpaced(), raw=raw, hooks=self.hooks())
        self.assertIn("one trial each window", what)
        self.assertIn("at 100 a window, refill unrecorded", what)  # old evidence has no refill
        self.assertIn("separate hook-cost trials measured 0 to 34", what)
        self.assertIn("0 to 43 without", what)
        _, what = judge.gate_1391(self.proof(), self.gated(), self.unpaced(), raw=raw)
        self.assertIn("one trial each window", what)
        self.assertIn("run-to-run spread not measured", what)

    def test_1391_and_its_count_proof_say_what_their_one_trial_each_rules_out(self):
        ok, text = judge.count_proof(self.proof())
        self.assertTrue(ok, text)
        self.assertIn("its 600 commands counted exactly rule out a miscount at more than 0.5 % of commands at 95 %",
                      text)
        verdict, what = judge.gate_1391(self.proof(), self.gated(), self.unpaced())
        self.assertEqual(verdict, judge.PASSED, what)
        sent = 500 * len(judge.GATE_EVENTS)
        self.assertIn("one trial of each event: %d commands with none lost rule out a loss at more than %.2f %% of "
                      "commands at 95 %%" % (sent, judge.ruled_out_rate(sent) * 100), what)
        self.assertIn("a loss bunched in one moment is not ruled out", what)

    def test_1391_is_not_yet_without_its_proof_its_events_or_its_unpaced_run(self):
        self.assertEqual(judge.gate_1391(self.proof(paced_sc=599), self.gated(), self.unpaced())[0], judge.NOT_YET)
        short = {"events": self.gated()["events"][:2]}
        self.assertEqual(judge.gate_1391(self.proof(), short, self.unpaced())[0], judge.NOT_YET)
        self.assertEqual(judge.gate_1391(self.proof(), self.gated(), None)[0], judge.NOT_YET)
        # an unpaced run that lost nothing shows no repair
        self.assertEqual(judge.gate_1391(self.proof(), self.gated(), self.unpaced(lost=0, repairs=0))[0], judge.NOT_YET)

    def test_a_hit_s_lateness_is_read_against_the_grid_of_the_hits_before_the_mark(self):
        period, phase = 0.125, 0.03
        before = [phase + k * period + jitter for k, jitter in zip(range(40), [0.001, -0.001, 0.002, 0.0] * 10)]
        mark = before[-1] + 0.05
        # the burst holds the next two steps' hits back 40 and 20 ms, then the grid again
        after = [mark + 0.075 + 0.04, mark + 0.075 + period + 0.02, mark + 0.075 + 2 * period]
        out = section1391.hit_lateness(before + after, mark, period)
        self.assertAlmostEqual(out["max_abs_phase_s"], 0.04, delta=0.002)  # within the grid's own jitter
        self.assertLessEqual(out["baseline_spread_s"], 0.0031)
        self.assertEqual(out["hits_after"], 3)
        self.assertIsNone(section1391.hit_lateness(after, mark, period))  # no grid before the mark

    def test_recall_phase_does_not_assign_an_ambiguous_hit_to_a_step(self):
        period = .25
        before = [period * i for i in range(12)]
        for delay, phase in ((.249, -.001), (.250, 0), (.251, .001)):
            after = [3 + period * i + delay for i in range(4)]
            for arrivals in (after, after[1:]):
                measured = section1391.hit_lateness(before + arrivals, 2.99, period)
                self.assertIsNone(measured.get("max_late_s"))
                self.assertEqual(measured["phase_offsets_s"], [phase] * (len(arrivals) - 1))
        _, text = judge.gate_1391(self.proof(), self.gated(), self.unpaced(),
                                  lateness={"text": "the latest hit 0 ms"})
        self.assertIn("whole-step delay", text)
        self.assertNotIn("latest hit 0 ms", text)

    def test_a_silent_voice_is_unseen_when_its_own_bucket_lost_nothing(self):
        before = ([10, 10, 10, 10, 10, 10, 10, 5, 0], [10, 10, 10, 10, 10, 10, 10, 5, 0])
        after = ([30, 30, 30, 30, 30, 30, 30, 6, 0], [30, 30, 29, 10, 30, 30, 30, 6, 0])
        gaps = section1391.bucket_gaps(before, after)
        self.assertEqual(gaps, [0, 0, 1, 20, 0, 0, 0, 0, 0])
        wrong = [{"voice": 2, "field": "running", "lua": 1, "engine": 0},
                 {"voice": 2, "field": "voice_synth", "lua": 1, "engine": 0},
                 {"voice": 3, "field": "running", "lua": 1, "engine": 0},
                 {"voice": 4, "field": "source", "lua": 0, "engine": 1}]
        # voice 2 lost none of its commands: the check cannot see it; 3 and 4 lost some
        self.assertEqual(section1391.unseen_voices(gaps, wrong), [2])
        self.assertEqual(section1391.unseen_voices(gaps, []), [])

    def test_the_lateness_bursts_fall_at_phases_spread_over_a_step(self):
        # the sequencer's steps keep their own anchor, so no sync lands a
        # burst just before one: the bursts' phases cover the step instead
        period = 0.25
        sleeps = section1391.burst_phases(period, 8)
        self.assertEqual(len(sleeps), 8)
        self.assertTrue(all(0 <= s < period for s in sleeps))
        gaps = sorted(sleeps) + [sorted(sleeps)[0] + period]
        self.assertLessEqual(max(b - a for a, b in zip(gaps, gaps[1:])), period / 8 + 1e-4)  # sleeps rounded to 0.1 ms
        self.assertEqual(len(section1391.burst_phases(period, 1)), 1)

    def run_lua(self, program):
        lua = shutil.which("lua") or shutil.which("luajit")
        if not lua:
            self.skipTest("no lua on PATH")
        import subprocess
        done = subprocess.run([lua, "-"], input=program.encode(), stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                              cwd=os.path.join(HERE, "..", ".."), timeout=30)
        return done.returncode, done.stdout.decode()

    def test_the_lateness_step_keeps_everything_it_sets(self):
        # every param the setup and the bursts set, and the steps' levels, are kept (and so put back)
        texts = section1391.LATENESS_SETUP + section1391.BURST_AT_PHASE
        globals_set = set(re.findall(r'params:set\("([a-z_]+)",', texts))
        voice_keys_set = set(re.findall(r'params:set\("v" \.\. v \.\. "_([a-z_]+)"', texts))
        self.assertTrue(globals_set and voice_keys_set)
        self.assertLessEqual(globals_set, set(section1391.LATENESS_GLOBALS))
        self.assertLessEqual(voice_keys_set, set(section1391.LATENESS_VOICE_KEYS))
        self.assertIn("set_level", section1391.LATENESS_SETUP)
        self.assertIn("set_level", section1391.LATENESS_PUT_BACK)
        self.assertIn("for s = 1, %d" % section1391.LATENESS_STEPS, section1391.LATENESS_SETUP % (1, 1, 1))
        self.assertIn("pattern_toggle", section1391.LATENESS_SETUP)
        self.assertIn("pattern_toggle", section1391.LATENESS_PUT_BACK)

    def test_the_lateness_step_s_keep_and_put_back_restore_the_script_on_the_stubs(self):
        # the chunks the step sends matron, run in plain Lua against a script's params, patterns and transport:
        # a clean run, and a run after one killed between its keep and its put-back (whose rig_kept1391 holds the
        # script as found: the next keep puts it back first, never keeping the killed run's settings over it)
        keep, put_back = section1391.lateness_keep(), section1391.LATENESS_PUT_BACK
        setup = section1391.LATENESS_SETUP % (section1391.BPM, section1391.VOICES, section1391.DIVISION)
        bursts = [section1391.BURST_AT_PHASE % (section1391.DIVISION_BEATS, sleep, section1391.VOICES, source)
                  for sleep, source in ((0.0, 2), (0.1, 12))]
        killed_run = "run(%r)\nrun(%r)\n%s\n" % (keep, setup, "\n".join("run(%r)" % b for b in bursts))
        for playing, killed in (("false", ""), ("true", ""), ("false", killed_run), ("true", killed_run)):
            program = """
local values = {clock_tempo = 90, scene_sequencer_enabled = 1}
for v = 1, 7 do
  values["v" .. v .. "_source"] = v; values["v" .. v .. "_seq_length"] = 8 + v
  values["v" .. v .. "_seq_division"] = 3; values["v" .. v .. "_seq_swing"] = 55
end
params = {get = function(_, id) assert(values[id] ~= nil, "no param " .. id); return values[id] end,
          set = function(_, id, value) assert(values[id] ~= nil, "no param " .. id); values[id] = value end}
local S = {pattern_playing = %s, patterns = {}, voices = {}, lib = {sequencer = {}}}
for v = 1, 7 do S.voices[v] = {active = v == 3}; S.patterns[v] = {}; for s = 1, 16 do S.patterns[v][s] = (v + s) %% 4 end end
S.lib.sequencer.set_level = function(v, s, level) S.patterns[v][s] = level end
function toggle_voice(v) S.voices[v].active = not S.voices[v].active end
function pattern_toggle() S.pattern_playing = not S.pattern_playing; if S.pattern_playing then S.voices[1].active = true end end
rig = {state = function() return S end, status = function() end, stop_all = function() for v=1,7 do if S.voices[v].active then toggle_voice(v) end end end}
clock = {run = function(f) f() end, sync = function() end, sleep = function() end}
osc = {send_crone = function() end}
local function snapshot()
  local ids, out = {}, {}
  for id in pairs(values) do ids[#ids + 1] = id end
  table.sort(ids)
  for _, id in ipairs(ids) do out[#out + 1] = id .. "=" .. tostring(values[id]) end
  for v = 1, 7 do out[#out + 1] = table.concat(S.patterns[v], ",") end
  for v = 1, 7 do out[#out+1] = tostring(S.voices[v].active) end
  out[#out + 1] = tostring(S.pattern_playing)
  return table.concat(out, " ")
end
local before = snapshot()
local function run(text) assert(load(text))() end
%s
if rig_kept1391 then
  run(%r)
  run(%r)
  assert(snapshot() == before, "the interrupted run's state was not restored")
  run(%r)
  run(%r)
end
run(%r)
run(%r)
%s
assert(snapshot() ~= before, "the setup changed nothing")
run(%r)
run(%r)
print(snapshot() == before and "same" or ("differs: " .. snapshot() .. " / " .. before))
print("kept left: " .. tostring(rig_kept1391))
""" % (playing, killed, section1391.lateness_state(kept=True), put_back, section1391.lateness_state(),
       section1391.LATENESS_FORGET, keep, setup, "\n".join("run(%r)" % b for b in bursts),
       section1391.LATENESS_STOP, put_back)
            code, output = self.run_lua(program)
            self.assertEqual(code, 0, (playing, bool(killed), output))
            self.assertIn("same", output, (playing, bool(killed)))
            self.assertIn("kept left: table", output)
            if killed:
                saved, restored = [line for line in output.splitlines() if line.startswith("rig-state1391 ")]
                self.assertEqual(saved, restored)

    def test_a_set_s_first_scene_name_with_a_space_matches_the_driver_s_report_of_it(self):
        # the driver's report line writes a space as "_" (rig.report_line); the file's name is read as it is
        problems, _ = judge.set_shown_loaded("tide", ["tide"], {"scene": "1", "name": "low_tide"}, "low tide")
        self.assertEqual(problems, [])
        problems, _ = judge.set_shown_loaded("tide", ["tide"], {"scene": "1", "name": "glass"}, "low tide")
        self.assertEqual(problems, ["ended on scene 'glass', not its first scene 'low tide'"])
        problems, _ = judge.set_shown_loaded("tide", ["tide"], {"scene": "1", "name": "low_tides"}, "low tide")
        self.assertEqual(len(problems), 1)

    def test_the_lateness_step_reads_the_script_before_and_after_and_names_what_differs(self):
        # LATENESS_STATE run on the stubs before the keep, after the setup and after the put-back: the put-back's
        # reading equals the first (no difference), the setup's differs and each difference is named
        keep, put_back = section1391.lateness_keep(), section1391.LATENESS_PUT_BACK
        setup = section1391.LATENESS_SETUP % (section1391.BPM, section1391.VOICES, section1391.DIVISION)
        state = section1391.lateness_state()
        program = """
local values = {clock_tempo = 90, scene_sequencer_enabled = 1}
for v = 1, 7 do
  values["v" .. v .. "_source"] = v; values["v" .. v .. "_seq_length"] = 8 + v
  values["v" .. v .. "_seq_division"] = 3; values["v" .. v .. "_seq_swing"] = 55
end
params = {get = function(_, id) assert(values[id] ~= nil, "no param " .. id); return values[id] end,
          set = function(_, id, value) assert(values[id] ~= nil, "no param " .. id); values[id] = value end}
local S = {pattern_playing = false, patterns = {}, voices = {}, lib = {sequencer = {}}}
for v = 1, 7 do S.voices[v] = {active = v == 3}; S.patterns[v] = {}; for s = 1, 16 do S.patterns[v][s] = (v + s) %% 4 end end
S.lib.sequencer.set_level = function(v, s, level) S.patterns[v][s] = level end
function toggle_voice(v) S.voices[v].active = not S.voices[v].active end
function pattern_toggle() S.pattern_playing = not S.pattern_playing; if S.pattern_playing then S.voices[1].active = true end end
rig = {state = function() return S end, status = function() end, stop_all = function() for v=1,7 do if S.voices[v].active then toggle_voice(v) end end end}
local function run(text) assert(load(text))() end
run(%r)
run(%r)
run(%r)
run(%r)
run(%r)
run(%r)
""" % (state, keep, setup, state, put_back, state)
        code, output = self.run_lua(program)
        self.assertEqual(code, 0, output)
        readings = [section1391.parse_state(line) for line in output.splitlines() if line.startswith("rig-state1391 ")]
        self.assertEqual(len(readings), 3, output)
        before, during, after = readings
        self.assertEqual(before["clock_tempo"], "90")
        self.assertEqual(before["v3_levels"], ",".join(str((3 + s) % 4) for s in range(1, 17)))
        self.assertEqual(before["playing"], "false")
        self.assertEqual(before["v3_active"], "true")
        self.assertEqual(before["v7_active"], "false")
        self.assertEqual(len(before), 3 + 7 * 6)
        self.assertEqual(section1391.state_differences(before, after), [])
        differences = section1391.state_differences(before, during)
        self.assertIn("clock_tempo: 90 before, %d after" % section1391.BPM, differences)
        self.assertIn("playing: false before, true after", differences)
        self.assertTrue(any(d.startswith("v1_levels: ") for d in differences))
        self.assertEqual(section1391.state_differences(before, {}), ["%s: %s before, not read after" % (key, before[key])
                                                                     for key in sorted(before)])

    def test_1391_lateness_absent_or_partial_reads_cannot_match(self):
        for unread in ({}, {"clock_tempo": "90"}):
            with self.subTest(unread=unread):
                self.assertTrue(section1391.state_differences(unread, unread))
        self.assertTrue(section1391.state_differences({"clock_tempo": "90"}, {}))
        self.assertTrue(section1391.state_differences({}, {"clock_tempo": "90"}))

    def test_1391_lateness_only_discards_the_snapshot_after_a_complete_match(self):
        from unittest.mock import MagicMock

        before = {"clock_tempo": "90", "scene_sequencer_enabled": "1", "playing": "false"}
        for voice in range(1, 8):
            before.update({"v%d_%s" % (voice, key): value for key, value in
                           (("active", "true" if voice == 3 else "false"), ("source", str(voice)), ("seq_length", "16"), ("seq_division", "3"), ("seq_swing", "55"),
                            ("levels", ",".join(["10"] * 16)))})
        for after, verified in (({}, False), (dict(before, clock_tempo="120"), False), (before, True)):
            with self.subTest(verified=verified, after_tempo=after.get("clock_tempo")):
                rig = MagicMock()
                text = "rig-state1391 " + " ".join("%s=%s" % pair for pair in after.items()) if after else ""
                rig.device.lua.side_effect = ["rig-put1391 30", text, "rig-forgot1391"]
                result = section1391.restore_lateness(rig, before)
                self.assertEqual(result["verified"], verified, result)
                self.assertEqual(result["after"], after)
                sent = [call.args[0] for call in rig.device.lua.call_args_list]
                self.assertEqual(section1391.LATENESS_FORGET in sent, verified)

    def test_1391_fails_when_the_unpaced_run_s_loss_is_not_repaired_in_time(self):
        wrong = {"voice": 2, "field": "running", "lua": 1, "engine": 0}
        self.assertEqual(judge.gate_1391(self.proof(), self.gated(), self.unpaced(repairs=0))[0], judge.FAILED)
        self.assertEqual(judge.gate_1391(self.proof(), self.gated(), self.unpaced(mismatches_3s=[wrong]))[0],
                         judge.FAILED)


def osc_bytes(path, args):
    """An OSC message (int, float and string arguments), as matron sends one."""
    import struct

    def padded(text):
        raw = text.encode() + b"\0"
        return raw + b"\0" * (-len(raw) % 4)
    tags, body = ",", b""
    for arg in args:
        if isinstance(arg, int):
            tags, body = tags + "i", body + struct.pack(">i", arg)
        elif isinstance(arg, float):
            tags, body = tags + "f", body + struct.pack(">f", arg)
        else:
            tags, body = tags + "s", body + padded(arg)
    return padded(path) + padded(tags) + body


def pcap_bytes(frames, linktype=1):
    """A pcap file of (time, source port, destination port, payload) UDP
    datagrams on loopback (tcpdump -i lo's link type, Ethernet)."""
    import struct
    out = struct.pack("<IHHiIII", 0xa1b2c3d4, 2, 4, 0, 0, 65535, linktype)
    for at, sport, dport, payload in frames:
        udp = struct.pack(">HHHH", sport, dport, 8 + len(payload), 0) + payload
        ip = struct.pack(">BBHHHBBH4s4s", 0x45, 0, 20 + len(udp), 0, 0, 64, 17, 0, b"\x7f\0\0\1", b"\x7f\0\0\1") + udp
        frame = b"\0" * 12 + b"\x08\x00" + ip
        out += struct.pack("<IIII", int(at), int(round((at % 1) * 1e6)), len(frame), len(frame)) + frame
    return out


class Trace1391(unittest.TestCase):
    """#1391 and #1420's socket trace: every datagram into and out of
    sclang's socket captured on the device's loopback, against what sclang
    handled and for how long."""

    def test_an_osc_message_is_read_with_its_arguments(self):
        self.assertEqual(trace1391.osc_message(osc_bytes("/command/setGrainSource", [2, 12])),
                         ("/command/setGrainSource", [2, 12]))
        path, args = trace1391.osc_message(osc_bytes("/command/setGrainParam", [1, "bufPos", 0.5]))
        self.assertEqual((path, args), ("/command/setGrainParam", [1, "bufPos", 0.5]))

    def test_a_message_cut_by_the_capture_s_length_keeps_what_it_has(self):
        data = osc_bytes("/n_go", [1001, 2, -1, -1, 0])
        self.assertEqual(trace1391.osc_message(data[:-8]), ("/n_go", [1001, 2, -1]))
        self.assertEqual(trace1391.osc_message(b"\x00\x01"), (None, []))

    def test_a_server_command_sent_by_number_is_named(self):
        # sclang sends Synth.newMsg's [9, ...] and freeMsg's [11, ...] with the
        # command's number as the address (an int32), as scsynth takes them
        import struct
        data = osc_bytes("/x", ["strataGrainRing", 1200, 0, 3])
        numbered = struct.pack(">i", 9) + data[4:]
        self.assertEqual(trace1391.osc_message(numbered), ("/s_new", ["strataGrainRing", 1200, 0, 3]))
        freed = struct.pack(">i", 11) + osc_bytes("/x", [1200])[4:]
        self.assertEqual(trace1391.osc_message(freed), ("/n_free", [1200]))

    def test_a_bundle_gives_its_messages(self):
        import struct
        inner = osc_bytes("/s_new", ["strataGrainRing", 1200, 0, 3])
        bundle = b"#bundle\0" + struct.pack(">Q", 1) + struct.pack(">i", len(inner)) + inner
        self.assertEqual(trace1391.osc_message(bundle), ("#bundle", [("/s_new", ["strataGrainRing", 1200, 0, 3])]))

    def test_a_pcap_file_reads_back_each_datagram(self):
        frames = [(100.25, 40000, 57120, osc_bytes("/command/voiceOn", [0, 220.0])),
                  (100.5, 57110, 57120, osc_bytes("/n_go", [1001, 2, -1, -1, 0]))]
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "a.pcap")
            with open(path, "wb") as handle:
                handle.write(pcap_bytes(frames))
            packets = trace1391.read_pcap(path)
        self.assertEqual([(round(p[0], 3), p[1], p[2]) for p in packets], [(100.25, 40000, 57120), (100.5, 57110, 57120)])
        self.assertEqual(trace1391.osc_message(packets[1][3])[0], "/n_go")

    def test_datagrams_are_told_apart_by_where_they_go(self):
        packets = [(1.0, 40000, 57120, osc_bytes("/command/voiceOn", [0])),
                   (1.1, 57110, 57120, osc_bytes("/n_go", [5])),
                   (1.2, 57120, 57110, osc_bytes("/n_set", [5])),
                   (1.3, 40000, 57120, osc_bytes("/rig/zero", [])),
                   (1.4, 57120, 8888, osc_bytes("/poll/value", [1]))]
        kinds = [d["kind"] for d in trace1391.classify(packets)]
        self.assertEqual(kinds, ["command", "reply", "to_server", "rig", "to_matron"])
        self.assertEqual(trace1391.classify(packets)[0]["key"], ("/command/voiceOn", 0))

    def test_counts_by_window(self):
        self.assertEqual(trace1391.per_window([0.0, 0.001, 0.019, 0.02, 0.065], 0.0, 0.08, 0.02), [3, 1, 0, 1])

    def test_what_sclang_never_handled_is_found_in_order(self):
        captured = [("a", 0), ("b", 1), ("a", 0), ("c", 2), ("a", 0), ("d", 3)]
        received = [("a", 0), ("a", 0), ("d", 3)]
        self.assertEqual(trace1391.dropped(captured, received), [1, 3])
        self.assertEqual(trace1391.dropped(captured, captured), [])

    def test_the_socket_s_queue_is_read(self):
        self.assertEqual(trace1391.parse_rxq("10.5 0 31873\n10.6 4096 31873\nbad\n10.7 360448 31880\n"),
                         [(10.5, 0, 31873), (10.6, 4096, 31873), (10.7, 360448, 31880)])

    SC_TRACE = ("K 100.0 5000.0\nN 0 /command/setGrainSource\nN 1 /command/setGrainParam\nN 2 /n_go\n"
                "C 0 2 100.010 100.011 100.015\nC 1 2 100.012 100.015 100.0152\nC 1 3 100.013 100.0152 100.0154\n"
                "M 2 1001 100.014 100.016\nK 110.0 5010.0\n")

    def test_sclang_s_trace_is_read_on_the_epoch_clock(self):
        trace = trace1391.parse_sc_trace(self.SC_TRACE)
        self.assertEqual(trace["names"][0], "/command/setGrainSource")
        first = trace["commands"][0]
        self.assertEqual((first["name"], first["first"]), ("/command/setGrainSource", 2))
        self.assertAlmostEqual(first["read"], 5000.010, places=6)
        self.assertAlmostEqual(first["end"] - first["start"], 0.004, places=6)
        self.assertEqual(trace["messages"][0]["key"], ("/n_go", 1001))

    def test_handler_times_by_name(self):
        stats = trace1391.handler_stats(trace1391.parse_sc_trace(self.SC_TRACE)["commands"])
        self.assertEqual(stats["/command/setGrainSource"]["count"], 1)
        self.assertAlmostEqual(stats["/command/setGrainSource"]["mean_ms"], 4.0, places=3)
        self.assertAlmostEqual(stats["/command/setGrainParam"]["total_ms"], 0.4, places=3)

    def test_busy_time_by_window(self):
        commands = trace1391.parse_sc_trace(self.SC_TRACE)["commands"]
        busy = trace1391.busy_by_window(commands, 5000.0, 5000.04, 0.02)
        self.assertEqual(len(busy), 2)
        self.assertAlmostEqual(busy[0], 0.0044 / 0.02, places=3)
        self.assertEqual(busy[1], 0.0)

    def test_busy_time_ends_on_a_window_s_edge_in_floating_point(self):
        # at epoch times, (start + 0.02 - start) // 0.02 is 0 in floating
        # point, whose window ends where the handler starts: the first trace
        # on the device never returned
        start = 1796251761.0
        handler = [{"start": start + 0.02, "end": start + 0.03}]
        busy = trace1391.busy_by_window(handler, start, start + 0.1, 0.02)
        self.assertAlmostEqual(sum(busy) * 0.02, 0.01, places=6)

    def with_start_marker(self, packets, sc):
        marker = trace1391.START_PATH + "a" * 32
        start = min(p["t"] for p in packets) - 0.02
        wire = [{"kind": "rig", "path": marker, "t": start}] + packets
        messages = [{"name": marker, "read": start + 0.01}] + sc["messages"]
        return wire, dict(sc, messages=messages)

    def anchored_analysis(self, packets, sc, rxq, began, log="0 packets dropped by kernel"):
        wire, observed = self.with_start_marker(packets, sc)
        return trace1391.analyze(wire, observed, rxq, began, log)

    def anchored_waits(self, packets, commands):
        wire, observed = self.with_start_marker(packets, {"commands": commands, "messages": []})
        return trace1391.socket_waits(wire, commands, observed["messages"], capture_dropped=0)

    def test_the_longest_wait_in_the_socket(self):
        packets = [{"t": 5000.010, "kind": "command", "key": ("/command/setGrainSource", 2)},
                   {"t": 5000.011, "kind": "command", "key": ("/command/setGrainParam", 2)},
                   {"t": 5000.02, "kind": "to_matron"}]
        commands = trace1391.parse_sc_trace(self.SC_TRACE)["commands"]
        waits = self.anchored_waits(packets, commands[:2])
        self.assertAlmostEqual(waits[0], 0.001, places=6)
        self.assertAlmostEqual(waits[1], 0.004, places=6)

    def test_equal_keys_bound_the_wait_and_leave_the_lost_instant_open(self):
        packets = trace1391.classify([(t, 40000, 57120, osc_bytes("/command/setMasterDrift", [v]))
                                      for t, v in [(1.0, 0.1), (1.05, 0.2), (1.1, 0.3)]] +
                                     [(1.2, 57120, 8888, osc_bytes("/poll/value", [1]))])
        sc = trace1391.parse_sc_trace("K 0 0\nN 0 /command/setMasterDrift\nC 0 0 1.101 1.101 1.102\n")
        out = self.anchored_analysis(packets, sc, [], 1.0)
        loss = out["not_handled"]["command"]
        self.assertEqual(loss["by_key"], {"/command/setMasterDrift 0": 2})
        self.assertEqual((loss["count"], loss["ambiguous_count"], loss["at_s"]), (2, 2, []))
        for stat in ("wait_p95", "wait_max"):
            self.assertIsNone(out[stat + "_s"])
            self.assertEqual(out[stat + "_bounds_s"], [0.001, 0.101])
        self.assertEqual(self.anchored_waits(packets, sc["commands"]), [None])

    def test_read_deadlines_and_different_keys_anchor_identical_commands(self):
        packets = trace1391.classify([(t, 40000, 57120, osc_bytes("/command/" + name, [0]))
                                      for t, name in [(1.0, "a"), (1.1, "a"), (1.2, "b"), (1.3, "a")]] +
                                     [(1.4, 57120, 8888, osc_bytes("/poll/value", [1]))])
        sc = trace1391.parse_sc_trace("K 0 0\nN 0 /command/a\nN 1 /command/b\n"
                                      "C 0 0 1.05 1.14 1.15\nC 1 0 1.21 1.24 1.25\nC 0 0 1.31 1.34 1.35\n")
        out = self.anchored_analysis(packets, sc, [], 1.0)
        loss = out["not_handled"]["command"]
        self.assertEqual((loss["count"], loss["ambiguous_count"], loss["at_s"]), (1, 0, [0.1]))
        self.assertEqual(self.anchored_waits(packets, sc["commands"]), [0.14, 0.04, 0.04])
        self.assertEqual((out["wait_max_s"], out["wait_p95_s"]), (0.14, 0.14))

    def test_an_exact_control_survives_an_ambiguous_pair_and_reply(self):
        packets = trace1391.classify([
            (1.0, 40000, 57120, osc_bytes("/command/a", [1])),
            (1.1, 40000, 57120, osc_bytes("/command/a", [1])),
            (1.2, 40000, 57120, osc_bytes("/command/b", [2])),
            (1.3, 40000, 57120, osc_bytes("/command/lost", [3])),
            (1.4, 57110, 57120, osc_bytes("/n_go", [10])),
            (1.5, 57110, 57120, osc_bytes("/n_go", [10])),
            (1.6, 57120, 8888, osc_bytes("/poll/value", [1]))])
        sc = trace1391.parse_sc_trace("K 0 0\nN 0 /command/a\nN 1 /command/b\nN 2 /n_go\n"
                                      "C 0 1 1.15 1.15 1.16\nC 1 2 1.21 1.45 1.46\nM 2 10 1.51 1.52\n")
        out = self.anchored_analysis(packets, sc, [], 1.0)
        loss = out["not_handled"]["command"]
        self.assertEqual((loss["count"], loss["ambiguous_count"], loss["at_s"]), (2, 1, [0.3]))
        self.assertEqual(out["not_handled"]["reply"],
                         {"count": 1, "by_key": {"/n_go 10": 1}, "ambiguous_count": 1, "at_s": []})
        self.assertEqual(self.anchored_waits(packets, sc["commands"]), [None, 0.25])
        self.assertEqual(out["wait_max_s"], 0.25)

    def test_known_packet_loss_or_saturated_sclang_trace_withholds_attribution(self):
        from unittest.mock import patch
        packets = trace1391.classify([(1.0, 40000, 57120, osc_bytes("/command/a", [1])),
                                      (1.5, 57120, 8888, osc_bytes("/poll/value", [1]))])
        sc = trace1391.parse_sc_trace("K 0 0\nN 0 /command/a\nC 0 1 1.4 1.401 1.41\n")
        for cap, log in ((100, "1 packet dropped by kernel"), (100, ""), (1, "0 packets dropped by kernel")):
            with self.subTest(cap=cap), patch.object(trace1391, "TRACE_ROWS", cap):
                out = self.anchored_analysis(packets, sc, [], 1.0, log)
                self.assertIsNone(out["not_handled"]["command"]["count"])
                self.assertIsNone(out["wait_max_s"])

    def test_unanchored_capture_start_cannot_attribute_a_preexisting_queued_command(self):
        frames = [(1.0, 40000, 57120, osc_bytes("/command/repeated", [1])),
                  (1.5, 57120, 8888, osc_bytes("/poll/value", [1]))]
        sc = trace1391.parse_sc_trace("K 0 0\nN 0 /command/repeated\nC 0 1 1.01 1.011 1.015\n")
        out = trace1391.analyze(trace1391.classify(frames), sc, [], 1.0)
        self.assertEqual(out["captured"]["command"], 1)
        self.assertIsNone(out["not_handled"]["command"]["count"])
        self.assertIn("start marker", out["not_handled"]["command"]["error"])
        self.assertIsNone(out["wait_max_s"])

    def test_a_matching_read_after_tcpdump_cannot_prove_which_command_was_handled(self):
        frames = [(1.0, 40000, 57120, osc_bytes("/command/control", [0])),
                  (1.1, 40000, 57120, osc_bytes("/command/repeated", [1])),
                  (1.2, 57120, 8888, osc_bytes("/poll/value", [1]))]
        with tempfile.TemporaryDirectory() as folder:
            path = os.path.join(folder, "capture.pcap")
            with open(path, "wb") as handle:
                handle.write(pcap_bytes(frames))
            packets = trace1391.classify(trace1391.read_pcap(path))
        sc = trace1391.parse_sc_trace("K 0 0\nN 0 /command/control\nN 1 /command/repeated\n"
                                      "C 0 0 1.01 1.02 1.03\nC 1 1 5 5.001 5.002\n")
        out = self.anchored_analysis(packets, sc, [], 1.0)
        loss = out["not_handled"]["command"]
        self.assertIsNone(loss["count"])
        self.assertEqual(loss["count_bounds"], [0, 1])
        self.assertEqual(loss["by_key_bounds"], {"/command/repeated 1": [0, 1]})
        self.assertEqual(loss["at_s"], [])
        self.assertEqual(self.anchored_waits(packets, sc["commands"]), [0.02, None])
        self.assertEqual(out["wait_max_s"], 0.02)  # only the handler inside the wire capture

    def test_out_of_capture_sc_tail_and_unmatched_in_capture_read(self):
        frames = [(1.0, 40000, 57120, osc_bytes("/command/a", [0])),
                  (1.4, 57120, 8888, osc_bytes("/poll/value", [0]))]
        packets = trace1391.classify(frames)
        for when, expected in [(1.5, 0), (1.3, None)]:
            sc = trace1391.parse_sc_trace("K 0 0\nN 0 /command/a\nC 0 0 1.1 1.1 1.11\n"
                                          "C 0 0 %s %s 1.51\n" % (when, when))
            out = self.anchored_analysis(packets, sc, [], 1.0)
            self.assertEqual(out["not_handled"]["command"]["count"], expected)
            self.assertEqual(out["wait_max_s"], 0.1 if expected == 0 else None)

    def test_a_trace_names_the_commands_and_replies_sclang_never_handled(self):
        packets = trace1391.classify([
            (5000.010, 40000, 57120, osc_bytes("/command/setGrainSource", [2, 12])),
            (5000.011, 40000, 57120, osc_bytes("/command/setGrainParam", [2, "bufPos", 0.5])),
            (5000.0115, 40000, 57120, osc_bytes("/command/voiceOn", [4, 220.0])),
            (5000.012, 40000, 57120, osc_bytes("/command/setGrainParam", [3, "bufPos", 0.5])),
            (5000.0135, 57110, 57120, osc_bytes("/n_go", [1000, 2, -1, -1, 0])),
            (5000.0136, 57110, 57120, osc_bytes("/n_go", [1001, 2, -1, -1, 0])),
            (5000.020, 57120, 8888, osc_bytes("/poll/value", [1]))])
        sc = trace1391.parse_sc_trace(self.SC_TRACE)
        rxq = [(5000.0, 0, 10), (5000.0116, 360448, 11), (5000.02, 0, 12)]
        out = self.anchored_analysis(packets, sc, rxq, 5000.0, "2 packets captured\n0 packets dropped by kernel\n")
        self.assertEqual(out["captured"]["command"], 4)
        self.assertEqual(out["not_handled"]["command"]["by_key"], {"/command/voiceOn 4": 1})
        self.assertEqual(out["not_handled"]["reply"]["by_key"], {"/n_go 1000": 1})
        self.assertEqual((out["rxq_max_bytes"], out["rxq_drops"], out["capture_dropped"]), (360448, 2, 0))
        self.assertAlmostEqual(out["handlers"]["/command/setGrainSource"]["max_ms"], 4.0, places=3)
        # what sclang handled before the capture's first datagram is no part of it
        early = self.SC_TRACE.replace("C 0 2 100.010", "C 1 2 99.0 99.0 99.001\nC 0 2 100.010")
        out = self.anchored_analysis(packets, trace1391.parse_sc_trace(early), rxq, 5000.0)
        self.assertEqual(out["not_handled"]["command"]["by_key"], {"/command/voiceOn 4": 1})

    def test_each_node_s_fate_is_followed_through_the_socket(self):
        import struct

        def bundle(*messages):
            out = b"#bundle\0" + struct.pack(">Q", 1)
            for message in messages:
                out += struct.pack(">i", len(message)) + message
            return out
        packets = trace1391.classify([
            (10.0, 57120, 57110, bundle(osc_bytes("/s_new", ["strataGrainRing", 1001, 0, 3, "out", 40]),
                                        osc_bytes("/s_new", ["strataMod", 1002, 1, 4, "in", 20]))),
            (10.01, 57110, 57120, osc_bytes("/n_go", [1001, 3, -1, -1, 0])),
            (10.01, 57110, 57120, osc_bytes("/n_go", [1002, 4, -1, -1, 0])),
            (10.6, 57120, 57110, bundle(osc_bytes("/error", [-1]), osc_bytes("/n_free", [1001]),
                                        osc_bytes("/error", [-2]))),
            (10.61, 57110, 57120, osc_bytes("/n_end", [1001, 3, -1, -1, 0]))])
        sc = trace1391.parse_sc_trace("K 0 0\nN 0 /n_go\nN 1 /n_end\nM 0 1002 10.02 10.02\nM 1 1001 10.62 10.62\n")
        fates = trace1391.node_fates(packets, sc)
        self.assertEqual(fates[1001]["def"], "strataGrainRing")
        self.assertEqual(fates[1001]["controls"], {"out": 40})
        self.assertEqual((fates[1001]["n_go"], fates[1001]["n_go_handled"]), (True, False))
        self.assertAlmostEqual(fates[1001]["freed_by_sclang_after_s"], 0.6, places=6)
        self.assertEqual((fates[1002]["n_go_handled"], fates[1002]["freed_by_sclang_after_s"]), (True, None))
        self.assertEqual(trace1391.killed_after_lost_start(fates), [1001])

    def test_the_engine_s_record_of_each_voice_is_read(self):
        state = trace1391.parse_state("rig-state 2 source=0 running=0 synths=-,-,1012p releasing= fading=1001 "
                                      "cutting= unconfirmed= readers=\nrig-state-end\n")
        self.assertEqual(state[2]["synths"], "-,-,1012p")
        self.assertEqual(state[2]["fading"], "1001")
        self.assertEqual(state[2]["readers"], "")


class DeviceFiles(unittest.TestCase):
    """The data files a step sets aside and puts back, the saves it removes, in one place each."""

    def setUp(self):
        inside_window(self)  # these steps' stand-ins run inside the set-aside window (#1792)

    def shell_device(self, home):
        """A device whose ssh runs each command in `home` with the real shell."""
        import subprocess

        class Shell:
            commands = []

            def ssh(self, command, timeout=60, check=True):
                self.commands.append(command)
                done = subprocess.run(["sh", "-c", command], cwd=home, stdout=subprocess.PIPE,
                                      stderr=subprocess.STDOUT)
                out = done.stdout.decode()
                if check and done.returncode:
                    raise norns.RigError(out)
                return out if check else (done.returncode, out)
        return Shell()

    def test_an_identical_legacy_kept_original_can_be_adopted_without_changing_the_live_file(self):
        with tempfile.TemporaryDirectory() as home:
            data, audio = os.path.join(home, "dust/data/strata"), os.path.join(home, norns.RIG_AUDIO)
            os.makedirs(data)
            os.makedirs(audio)
            with open(os.path.join(data, "buffers.data"), "w") as handle:
                handle.write("the original")
            shutil.copy2(os.path.join(data, "buffers.data"), os.path.join(audio, "kept-buffers.data"))

            class Rig:
                device = self.shell_device(home)
                out = home
            entries = [("dust/data/strata", "buffers.data"), ("dust/data/strata", "buf8.peaks")]
            kept = norns.keep_files(Rig, entries)
            with open(os.path.join(data, "buffers.data")) as handle:
                self.assertEqual(handle.read(), "the original")
            with open(os.path.join(data, "buffers.data"), "w") as handle:
                handle.write("changed by this run")
            with open(os.path.join(data, "buf8.peaks"), "w") as handle:
                handle.write("made by this run")
            norns.put_back_files(Rig, kept)
            with open(os.path.join(data, "buffers.data")) as handle:
                self.assertEqual(handle.read(), "the original")
            self.assertFalse(os.path.exists(os.path.join(data, "buf8.peaks")))  # absent before: removed by name
            self.assertEqual(os.listdir(audio), [])

    def test_a_window_reopened_the_same_day_never_takes_the_last_window_s_backup(self):
        # #2042: the kept folder's name carries only the day, and a reopen sets aside the same player's folder
        # (same name, same inode); its identity (filesystem, inode, change time) differs, so nothing of window A's
        # backup is put into window B's first-run folder, and the backup is discarded with a logged line
        from pathlib import Path
        with tempfile.TemporaryDirectory() as home:
            data, kept_folder = Path(home, "dust/data/strata"), Path(home, "dust/data/strata-kept-2026-12-06")
            audio = Path(home, norns.RIG_AUDIO)
            audio.mkdir(parents=True)
            data.mkdir(parents=True)
            (data / "buffers.data").write_text("player")
            data.rename(kept_folder)  # window A
            data.mkdir()
            (data / "buffers.data").write_text("window A first run")
            logged = []

            class Rig:
                device = self.shell_device(home)
                out = home
                log = staticmethod(logged.append)
            entries = [("dust/data/strata", "buffers.data")]
            kept = norns.keep_files(Rig, entries)
            self.assertEqual(kept.record["window"], "strata-kept-2026-12-06")
            (data / "buffers.data").write_text("changed in window A")
            # window A closed by hand, window B opened the same day
            (data / "buffers.data").unlink()
            data.rmdir()
            kept_folder.rename(data)
            data.rename(kept_folder)
            data.mkdir()
            (data / "buffers.data").write_text("window B first run")
            self.assertEqual(norns.open_window(Rig), "strata-kept-2026-12-06")
            self.assertFalse(norns.kept_here(Rig, kept.record))
            with self.assertRaises(norns.RigError) as refused:
                norns.put_back_files(Rig, kept)
            self.assertIn("nothing put back", str(refused.exception))
            self.assertEqual((data / "buffers.data").read_text(), "window B first run")
            # the next step to keep files settles it: discarded, logged, nothing of A's in B
            later = norns.keep_files(Rig, entries)
            self.assertTrue(any("discarded" in line and "another window of the same name" in line for line in logged),
                            logged)
            self.assertEqual((data / "buffers.data").read_text(), "window B first run")
            (data / "buffers.data").write_text("changed in window B")
            norns.put_back_files(Rig, later)  # within window B, B's own backup goes back as ever
            self.assertEqual((data / "buffers.data").read_text(), "window B first run")
            self.assertEqual(list(audio.iterdir()), [])
            self.assertEqual((kept_folder / "buffers.data").read_text(), "player")
            self.assertTrue(norns.WINDOW_ID.fullmatch(kept.record["window_id"]), kept.record)
            # a backup kept in a window before its identity was recorded is another window's: never applied
            self.assertFalse(norns.same_window(dict(later.record, window_id=None), *norns.open_window_identity(Rig)))
            self.assertTrue(norns.same_window({"window": None}, None, None))

    def test_file_backup_errors_do_not_allow_a_workload_or_delete_the_original(self):
        from pathlib import Path
        from unittest.mock import Mock
        from types import SimpleNamespace
        for after_copy in (False, True):
            with self.subTest(after_copy=after_copy), tempfile.TemporaryDirectory() as home:
                audio = Path(home, norns.RIG_AUDIO)
                audio.mkdir(parents=True)
                data = Path(home, "data")
                data.mkdir()
                files = [("data", "a.data"), ("data", "b.data")]
                for _, name in files:
                    (data / name).write_text("original " + name)
                shell = self.shell_device(home)
                def interrupted(cmd, timeout=60, check=True):
                    # The old first pass recovers previous copies without making a new one.
                    if "b.data" not in cmd or cmd.startswith("if [ -f"):
                        return shell.ssh(cmd, timeout, check)
                    if after_copy:
                        shell.ssh(cmd, timeout, check)
                    if check:
                        raise norns.RigError("transport lost")
                    return 255, "transport lost"
                rig = SimpleNamespace(device=SimpleNamespace(ssh=interrupted), out=home)
                workload = Mock()
                with self.assertRaises(norns.RigError):
                    kept = norns.keep_files(rig, files)
                    workload()
                    norns.put_back_files(rig, kept)
                workload.assert_not_called()
                self.assertEqual([(data / name).read_text() for _, name in files], ["original a.data", "original b.data"])
                rig.device = shell
                kept = norns.keep_files(rig, files)
                self.assertEqual(kept, dict.fromkeys(files, True))
                for _, name in files:
                    (data / name).write_text("run")
                norns.put_back_files(rig, kept)
                self.assertEqual([(data / name).read_text() for _, name in files], ["original a.data", "original b.data"])
                self.assertEqual(list(audio.iterdir()), [])

    def test_backup_distinguishes_absent_from_uninspectable_and_recovers_an_absent_original(self):
        from pathlib import Path
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory() as home:
            audio = Path(home, norns.RIG_AUDIO)
            audio.mkdir(parents=True)
            data = Path(home, "data")
            data.mkdir()
            rig = SimpleNamespace(device=self.shell_device(home), out=home)
            (data / "not-a-folder").write_text("unchanged")
            with self.assertRaises(norns.RigError):
                norns.keep_files(rig, [("data/not-a-folder", "user.data")])
            (data / "link").symlink_to(data / "missing")
            with self.assertRaises(norns.RigError):
                norns.keep_files(rig, [("data", "link")])
            entry = ("data", "empty.data")
            self.assertEqual(norns.keep_files(rig, [entry]), {entry: False})
            (data / entry[1]).write_text("made by interrupted run")
            again = norns.keep_files(rig, [entry])
            self.assertEqual(again, {entry: False})
            self.assertFalse((data / entry[1]).exists())
            norns.put_back_files(rig, again)
            self.assertEqual(list(audio.iterdir()), [])

    def test_cleaning_a_transaction_preserves_names_outside_its_exact_members(self):
        from pathlib import Path
        import kept_file
        foreign_names = ("000", "99", "1", "done-099", "intent-0002.json", ".strata-rig-copy-abcdefgh.part")
        for phase in ("active", "pending", "retired"):
            with self.subTest(phase=phase), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                live = root / "user"
                live.write_bytes(b"original")
                args = dict(token="a"*32, owner=["host", directory], entries=[[directory, "user"], [directory, "absent"]])
                kept_file.command(root, "prepare", args)
                folder = root / ("kept-files." + phase)
                if phase != "pending":
                    kept_file.command(root, "activate", args)
                    live.write_bytes(b"workload")
                    kept_file.command(root, "restore", dict(args, indices=[0, 1], retain=False))
                    if phase == "retired":
                        (root / "kept-files.active").rename(folder)
                for name in foreign_names:
                    (folder / name).write_bytes(b"user")
                receipt_bytes = {p.name: p.read_bytes() for p in folder.iterdir()}
                with self.assertRaises(OSError):
                    kept_file.command(root, "finish" if phase == "active" else "prepare", args)
                self.assertEqual({p.name: p.read_bytes() for p in folder.iterdir()}, receipt_bytes)
                self.assertEqual(live.read_bytes(), b"original")
                for name in foreign_names:
                    (folder / name).unlink()
                kept_file.command(root, "finish" if phase == "active" else "prepare", args)
                if phase == "retired":
                    self.assertFalse(folder.exists())

    def test_unproven_plans_and_manifests_cannot_authorize_unlinking_numbers(self):
        from pathlib import Path
        import kept_file
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            base = dict(token="a"*32, owner=["host", directory], files=[[directory, "a", True]])
            malformed = [
                {"files": [[None, None, True]]},
                dict(base, token=None), dict(base, token="next"),
                dict(base, owner=[]), dict(base, owner=["", directory]), dict(base, owner=["host", "rel"]),
                dict(base, files=[[None, "a", True]]), dict(base, files=[["", "a", True]]),
                dict(base, files=[["../outside", "a", True]]), dict(base, files=[[directory, None, True]]),
                dict(base, files=[[directory, "../a", True]]), dict(base, files=base["files"] * 2),
            ]
            next_run = dict(token="b"*32, owner=["host", directory], entries=[])
            for phase in ("pending", "retired", "active"):
                folder = root / ("kept-files." + phase)
                folder.mkdir()
                receipt = folder / ("manifest.json" if phase == "active" else "plan.json")
                original = folder / "0"
                original.write_bytes(b"unrecognized data")
                for record in malformed:
                    with self.subTest(phase=phase, record=record):
                        serialized = json.dumps(record)
                        receipt.write_text(serialized)
                        with self.assertRaises(OSError):
                            if phase == "active":
                                kept_file.command(root, "discard", {"token": record.get("token")})
                            else:
                                kept_file.command(root, "prepare", next_run)
                        self.assertEqual(original.read_bytes(), b"unrecognized data")
                        self.assertEqual(receipt.read_text(), serialized)
                original.unlink()
                receipt.unlink()
                folder.rmdir()

    def test_partial_prepare_and_retirement_keep_the_exact_cleanup_authority(self):
        from pathlib import Path
        from unittest.mock import patch
        import kept_file
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            live = root / "user"
            live.write_bytes(b"original")
            args = dict(token="a"*32, owner=["host", directory], entries=[[directory, "user"]])
            def cut_copy(source, target):
                Path(target).write_bytes(b"part")
                raise OSError("interrupted copy")
            pending = root / "kept-files.pending"
            with patch.object(kept_file.shutil, "copy2", cut_copy), \
                    patch.object(kept_file, "discard", side_effect=OSError("killed before cleanup")), \
                    self.assertRaises(OSError):
                kept_file.command(root, "prepare", args)
            self.assertFalse((pending / "manifest.json").exists())
            (pending / "99").write_bytes(b"user")
            with self.assertRaises(OSError):
                kept_file.command(root, "prepare", args)
            self.assertEqual((pending / "99").read_bytes(), b"user")
            (pending / "99").unlink()
            kept_file.command(root, "prepare", args)
            kept_file.command(root, "activate", args)
            kept_file.command(root, "restore", dict(args, indices=[0], retain=False))
            unlink = Path.unlink
            def cut_unlink(path, *options, **kwargs):
                if path.parent.name == "kept-files.retired" and path.name == "done-0":
                    raise OSError("cut during retire")
                return unlink(path, *options, **kwargs)
            with patch.object(Path, "unlink", cut_unlink), self.assertRaisesRegex(OSError, "cut during retire"):
                kept_file.command(root, "finish", args)
            retired = root / "kept-files.retired"
            (retired / "99").write_bytes(b"user")
            with self.assertRaises(OSError):
                kept_file.command(root, "finish", args)
            self.assertEqual((retired / "99").read_bytes(), b"user")
            (retired / "99").unlink()
            kept_file.command(root, "finish", args)
            self.assertFalse(retired.exists())
            self.assertEqual(live.read_bytes(), b"original")

    def test_recovery_leaves_unknown_children_and_symlinks_intact(self):
        from pathlib import Path
        import kept_file
        for role in ("pending", "retired"):
            for kind in ("unrecognized file", "directory", "symlink", "folder symlink"):
                with self.subTest(role=role, kind=kind), tempfile.TemporaryDirectory() as home:
                    root = Path(home)
                    folder = root / ("kept-files." + role)
                    outside = root / "outside"
                    outside.mkdir()
                    precious = outside / "0"
                    precious.write_bytes(b"user file")
                    if kind == "folder symlink":
                        folder.symlink_to(outside, target_is_directory=True)
                    else:
                        folder.mkdir()
                        (folder / "0").write_bytes(b"receipt")
                        if kind == "unrecognized file":
                            (folder / "user.data").write_bytes(b"keep")
                        elif kind == "directory":
                            (folder / "1").mkdir()
                            (folder / "1" / "user").write_bytes(b"keep")
                        else:
                            (folder / "1").symlink_to(precious)
                    pending = root / "kept-files.pending"
                    if role == "retired":
                        pending.mkdir()
                    with self.assertRaises(OSError):
                        kept_file.command(root, "prepare", {"token": "a"*32, "owner": ["host", home], "entries": []})
                    self.assertEqual(precious.read_bytes(), b"user file")
                    if kind == "folder symlink":
                        self.assertTrue(folder.is_symlink())
                    else:
                        self.assertEqual((folder / "0").read_bytes(), b"receipt")
                        if kind == "unrecognized file":
                            self.assertEqual((folder / "user.data").read_bytes(), b"keep")
                        elif kind == "directory":
                            self.assertEqual((folder / "1" / "user").read_bytes(), b"keep")
                        else:
                            self.assertTrue((folder / "1").is_symlink())

    def test_failed_group_preflight_never_authorizes_removing_a_later_user_file(self):
        from pathlib import Path
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory() as home:
            audio = Path(home, norns.RIG_AUDIO)
            audio.mkdir(parents=True)
            data = Path(home, "data")
            data.mkdir()
            (data / "blocked").write_bytes(b"not a folder")
            entries = [("data", "a"), ("data/blocked", "b")]
            rig = SimpleNamespace(device=self.shell_device(home), out=home)
            with self.assertRaises(norns.RigError):
                norns.keep_files(rig, entries)
            (data / "a").write_bytes(b"legitimate new file")
            (data / "blocked").unlink()
            (data / "blocked").mkdir()
            self.assertTrue(norns.keep_files(rig, entries)[entries[0]])
            self.assertEqual((data / "a").read_bytes(), b"legitimate new file")

    def test_partial_put_back_is_retryable_and_reaches_every_unrestored_file(self):
        from pathlib import Path
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory() as home:
            audio = Path(home, norns.RIG_AUDIO)
            audio.mkdir(parents=True)
            data = Path(home, "data")
            data.mkdir()
            entries = [("data", name) for name in ("a", "b", "c")]
            rig = SimpleNamespace(device=self.shell_device(home), out=home)
            for _, name in entries:
                (data / name).write_text("original " + name)
            kept = norns.keep_files(rig, entries)
            for _, name in entries:
                (data / name).write_text("workload")
            (data / "b").unlink()
            (data / "b").mkdir()
            with self.assertRaises(norns.RigError):
                norns.put_back_files(rig, kept)
            self.assertEqual((data / "c").read_text(), "original c")
            (data / "a").write_text("user edit after first restoration")
            (data / "b").rmdir()
            norns.put_back_files(rig, kept)
            self.assertEqual((data / "a").read_text(), "user edit after first restoration")
            self.assertEqual((data / "b").read_text(), "original b")
            self.assertEqual(list(audio.iterdir()), [])

    def test_lost_prepare_or_activation_ack_never_rolls_back_an_unstarted_workload(self):
        from pathlib import Path
        from types import SimpleNamespace
        import shlex
        for action in ("prepare", "activate"):
            with self.subTest(action=action), tempfile.TemporaryDirectory() as home:
                root = Path(home)
                (root / norns.RIG_AUDIO).mkdir(parents=True)
                (root / "data").mkdir()
                first, second = root / "run-a", root / "run-b"
                first.mkdir()
                second.mkdir()
                shell = self.shell_device(home)
                def lose_reply(command, **kwargs):
                    reply = shell.ssh(command, **kwargs)
                    if shlex.split(command)[-2] == action:
                        raise norns.RigError("lost " + action)
                    return reply
                entries = [("data", "a")]
                with self.assertRaisesRegex(norns.RigError, "lost " + action):
                    norns.keep_files(SimpleNamespace(device=SimpleNamespace(ssh=lose_reply), out=str(first)), entries)
                live = root / "data/a"
                live.write_text("new user file")
                retry = SimpleNamespace(device=shell, out=str(second))
                kept = norns.keep_files(retry, entries)
                self.assertEqual(kept, {entries[0]: True})
                self.assertEqual(live.read_text(), "new user file")
                norns.put_back_files(retry, kept)

    def test_retry_after_a_lost_restore_or_finish_ack_preserves_later_user_edits(self):
        from pathlib import Path
        from types import SimpleNamespace
        import shlex
        for action in ("restore", "finish"):
            with self.subTest(action=action), tempfile.TemporaryDirectory() as home:
                root = Path(home)
                (root / norns.RIG_AUDIO).mkdir(parents=True)
                (root / "data").mkdir()
                live = root / "data/a"
                live.write_text("original")
                shell = self.shell_device(home)
                rig = SimpleNamespace(device=shell, out=home)
                kept = norns.keep_files(rig, [("data", "a")])
                live.write_text("workload")
                def lose_reply(command, **kwargs):
                    result = shell.ssh(command, **kwargs)
                    if shlex.split(command)[-2] == action:
                        raise norns.RigError("lost " + action)
                    return result
                rig.device = SimpleNamespace(ssh=lose_reply)
                with self.assertRaisesRegex(norns.RigError, "lost " + action):
                    norns.put_back_files(rig, kept)
                self.assertEqual(live.read_text(), "original")
                live.write_text("user edit")
                rig.device = shell
                norns.put_back_files(rig, kept)
                norns.put_back_files(rig, kept)
                self.assertEqual(live.read_text(), "user edit")
                self.assertEqual(list((root / norns.RIG_AUDIO).iterdir()), [])

    def test_an_unavailable_owner_journal_blocks_destructive_recovery(self):
        from pathlib import Path
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory() as home:
            root = Path(home)
            (root / norns.RIG_AUDIO).mkdir(parents=True)
            (root / "data").mkdir()
            rig = SimpleNamespace(device=self.shell_device(home), out=home)
            kept = norns.keep_files(rig, [("data", "a")])
            norns.owner_journal(kept.record).unlink()
            live = root / "data/a"
            live.write_text("unknown origin")
            with self.assertRaisesRegex(norns.RigError, "owner receipt unread"):
                norns.keep_files(rig, [("data", "a")])
            self.assertEqual(live.read_text(), "unknown origin")

    def test_a_killed_section4_run_s_files_come_back_after_a_script_load(self):
        """#1795: a script load clears matron's Section 4 snapshot (its
        globals), so the parameter restore is lost; the kept files still
        come back, and the loss is logged. A snapshot matron still holds
        that is not the run's keeps the files back."""
        from pathlib import Path
        from types import SimpleNamespace
        import subprocess
        lua = shutil.which("lua") or shutil.which("luajit")
        if not lua:
            self.skipTest("no lua on PATH")
        token = "b" * 32
        for matron, restored in (("", True), ('rig_owner4 = "%s"' % ("c" * 32), False)):
            with self.subTest(matron=matron or "after a load"), tempfile.TemporaryDirectory() as home:
                root = Path(home)
                (root / norns.RIG_AUDIO).mkdir(parents=True)
                (root / "data").mkdir()
                live = root / "data/a"
                live.write_text("original")
                device = self.shell_device(home)

                def run(code, wait=5.0, until=None, matron=matron):
                    done = subprocess.run([lua, "-e", matron + "\n" + code], stdout=subprocess.PIPE,
                                          stderr=subprocess.STDOUT, timeout=30)
                    return done.stdout.decode()
                device.lua = run
                logged = []
                rig = SimpleNamespace(device=device, out=home, log=logged.append)
                kept = norns.keep_files(rig, [("data", "a")], defer_workload=True)
                norns.file_workload_phase(kept, "started section4 %s 3" % token)
                live.write_text("the step's change")
                # the run is killed here; Strata is loaded again; the next step keeps files
                if restored:
                    again = norns.keep_files(rig, [("data", "a")])
                    self.assertEqual(live.read_text(), "original")
                    self.assertTrue(any("lost with a script load" in line and "overwritten" in line
                                        for line in logged), logged)  # later edits are replaced, said so
                    norns.put_back_files(rig, again)
                    self.assertEqual(list((root / norns.RIG_AUDIO).iterdir()), [])
                else:
                    with self.assertRaisesRegex(norns.RigError, "Section 4 parameter restoration unconfirmed"):
                        norns.keep_files(rig, [("data", "a")])
                    self.assertEqual(live.read_text(), "the step's change")

    def window_home(self, home):
        """A device home whose player's folder holds buffers.data and
        buf8.peaks, set aside as yesterday's window, with a first-run
        folder holding only its own buffers.data."""
        from pathlib import Path
        root = Path(home)
        (root / norns.RIG_AUDIO).mkdir(parents=True)
        player = root / "dust/data/strata"
        player.mkdir(parents=True)
        (player / "buffers.data").write_text("the player's")
        (player / "buf8.peaks").write_text("the player's peaks")
        player.rename(root / "dust/data/strata-kept-2026-12-06")
        player.mkdir()
        (player / "buffers.data").write_text("first run")
        return root, player

    def test_a_backup_kept_inside_a_window_is_never_put_back_once_it_closed(self):
        """#1792 and #1795: a step killed inside the window, `step restore`,
        then a later step that keeps files: its recovery overwrites nothing
        and deletes nothing of the player's; the backup is discarded, logged."""
        from types import SimpleNamespace
        entries = [("dust/data/strata", "buffers.data"), ("dust/data/strata", "buf8.peaks")]
        with tempfile.TemporaryDirectory() as home:
            root, player = self.window_home(home)
            logged = []
            rig = SimpleNamespace(device=self.shell_device(home), out=home, log=logged.append)
            kept = norns.keep_files(rig, entries)
            (player / "buffers.data").write_text("the step's")
            # killed here; `step restore` puts the player's folder back
            (player / "buffers.data").unlink()
            player.rmdir()
            (root / "dust/data/strata-kept-2026-12-06").rename(player)
            again = norns.keep_files(rig, entries)
            self.assertEqual((player / "buffers.data").read_text(), "the player's")  # never overwritten
            self.assertEqual((player / "buf8.peaks").read_text(), "the player's peaks")  # never deleted
            self.assertTrue(any("discarded" in line and "strata-kept-2026-12-06" in line for line in logged), logged)
            self.assertEqual(kept.record.get("window"), "strata-kept-2026-12-06")
            self.assertIsNone(again.record.get("window", "missing"))
            norns.put_back_files(rig, again)
            self.assertEqual(list((root / norns.RIG_AUDIO).iterdir()), [])

    def test_the_window_s_restore_settles_its_backup_before_the_player_s_data_returns(self):
        """A step killed inside the window: `step restore` puts its first-run
        files back while the first-run folder is live, logs it, then restores."""
        import rig as rig_module
        from types import SimpleNamespace
        entries = [("dust/data/strata", "buffers.data"), ("dust/data/strata", "buf8.peaks")]
        with tempfile.TemporaryDirectory() as home:
            root, player = self.window_home(home)
            logged, order = [], []
            rig = SimpleNamespace(device=self.shell_device(home), out=home, log=logged.append)
            norns.keep_files(rig, entries)
            (player / "buffers.data").write_text("the step's")
            (player / "buf8.peaks").write_text("the step's peaks")

            def device_sh(*arguments, timeout=300):
                order.append(((player / "buffers.data").read_text(), (player / "buf8.peaks").exists()))
                for name in ("buffers.data", "buf8.peaks"):
                    if (player / name).exists():
                        (player / name).unlink()
                player.rmdir()
                (root / "dust/data/strata-kept-2026-12-06").rename(player)
                return 0, "restored"
            rig.device_sh = device_sh
            self.assertEqual(rig_module.restore_window(rig), (0, "restored"))
            self.assertEqual(order, [("first run", False)])  # settled into the first-run folder first
            self.assertTrue(any("settled before the window closed" in line for line in logged), logged)
            self.assertIsNone(norns.file_transaction(rig, "inspect"))
            self.assertEqual((player / "buffers.data").read_text(), "the player's")
            self.assertEqual((player / "buf8.peaks").read_text(), "the player's peaks")

    def test_a_backup_kept_inside_a_window_still_comes_back_inside_it(self):
        from types import SimpleNamespace
        entries = [("dust/data/strata", "buffers.data"), ("dust/data/strata", "buf8.peaks")]
        with tempfile.TemporaryDirectory() as home:
            root, player = self.window_home(home)
            rig = SimpleNamespace(device=self.shell_device(home), out=home, log=lambda text: None)
            norns.keep_files(rig, entries)
            (player / "buffers.data").write_text("the step's")
            (player / "buf8.peaks").write_text("the step's peaks")
            again = norns.keep_files(rig, entries)  # killed, then the next step in the same window
            self.assertEqual((player / "buffers.data").read_text(), "first run")
            self.assertFalse((player / "buf8.peaks").exists())
            norns.put_back_files(rig, again)

    def test_a_backup_of_the_player_s_own_files_waits_while_a_window_is_open(self):
        from types import SimpleNamespace
        entries = [("dust/data/strata", "buffers.data")]
        with tempfile.TemporaryDirectory() as home:
            root, player = self.window_home(home)
            (root / "dust/data/strata").rename(root / "first-run")
            (root / "dust/data/strata-kept-2026-12-06").rename(player)
            rig = SimpleNamespace(device=self.shell_device(home), out=home, log=lambda text: None)
            norns.keep_files(rig, entries)  # outside any window: the player's own
            (player / "buffers.data").write_text("the step's")
            player.rename(root / "dust/data/strata-kept-2026-12-06")  # killed; a window opens
            (root / "first-run").rename(player)
            with self.assertRaises(norns.RigError) as caught:
                norns.keep_files(rig, entries)
            for part in ("player's own", "`step restore`", "the next step that keeps files outside a window puts "
                         "them back", "By hand", "kept-files.active"):
                self.assertIn(part, str(caught.exception))
            self.assertEqual((player / "buffers.data").read_text(), "first run")
            player.rename(root / "first-run")  # the window closes: the player's originals come back
            (root / "dust/data/strata-kept-2026-12-06").rename(player)
            again = norns.keep_files(rig, entries)
            self.assertEqual((player / "buffers.data").read_text(), "the player's")
            norns.put_back_files(rig, again)

    def test_the_window_s_restore_says_the_player_s_own_backup_waits_for_the_next_step_outside(self):
        """#1795 round 2: a backup of the player's own files, waiting while a
        window is open, is named as such at `step restore`, never as one kept
        inside the window."""
        import rig as rig_module
        from types import SimpleNamespace
        entries = [("dust/data/strata", "buffers.data")]
        with tempfile.TemporaryDirectory() as home:
            root, player = self.window_home(home)
            (root / "dust/data/strata").rename(root / "first-run")
            (root / "dust/data/strata-kept-2026-12-06").rename(player)
            logged = []
            rig = SimpleNamespace(device=self.shell_device(home), out=home, log=logged.append)
            norns.keep_files(rig, entries)  # outside any window: the player's own
            (player / "buffers.data").write_text("the step's")
            player.rename(root / "dust/data/strata-kept-2026-12-06")  # killed; a window opens
            (root / "first-run").rename(player)
            rig.device_sh = lambda *arguments, timeout=300: (0, "restored")
            rig_module.restore_window(rig)
            line = [text for text in logged if text.startswith("restore:")]
            self.assertEqual(len(line), 1, logged)
            self.assertIn("the player's own", line[0])
            self.assertIn("the next step that keeps files outside a window puts them back", line[0])
            self.assertNotIn("inside this window", line[0])
            self.assertEqual((player / "buffers.data").read_text(), "first run")
            self.assertIsNotNone(norns.file_transaction(rig, "inspect"))  # still waiting, nothing discarded

    def test_no_put_back_crosses_a_window_whoever_asks_for_it(self):
        """#1792 round 2: a step's own put-back (Section 12's, the sliced Link
        fixture's, ...) after its window was restored by hand puts nothing
        back and deletes nothing: the backup stays for the next step's rules."""
        from types import SimpleNamespace
        entries = [("dust/data/strata", "buffers.data"), ("dust/data/strata", "buf8.peaks")]
        with tempfile.TemporaryDirectory() as home:
            root, player = self.window_home(home)
            rig = SimpleNamespace(device=self.shell_device(home), out=home, log=lambda text: None)
            kept = norns.keep_files(rig, entries)  # inside the window: first-run files
            (player / "buffers.data").write_text("the step's")
            for name in ("buffers.data",):  # restored by hand: the first-run folder goes, the player's returns
                (player / name).unlink()
            player.rmdir()
            (root / "dust/data/strata-kept-2026-12-06").rename(player)
            with self.assertRaisesRegex(norns.RigError, "strata-kept-2026-12-06"):
                norns.put_back_files(rig, kept)
            self.assertEqual((player / "buffers.data").read_text(), "the player's")
            self.assertEqual((player / "buf8.peaks").read_text(), "the player's peaks")
            self.assertIsNotNone(norns.file_transaction(rig, "inspect"))

    def test_a_backup_recorded_with_no_window_is_refused_and_never_applied(self):
        import socket
        import uuid
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory() as home:
            root, player = self.window_home(home)
            rig = SimpleNamespace(device=self.shell_device(home), out=home, log=lambda text: None)
            token = uuid.uuid4().hex
            owner = [socket.gethostname(), os.path.abspath(home)]
            # an earlier rig's record: no window in it
            norns.file_transaction(rig, "prepare", token=token, owner=owner,
                                   entries=[["dust/data/strata", "buffers.data"], ["dust/data/strata", "buf8.peaks"]])
            norns.file_transaction(rig, "activate", token=token)
            norns.owner_journal({"owner": owner, "token": token}).write_text("started")
            (player / "buffers.data").unlink()
            player.rmdir()
            (root / "dust/data/strata-kept-2026-12-06").rename(player)
            with self.assertRaisesRegex(norns.RigError, "kept-files.active"):
                norns.keep_files(rig, [("dust/data/strata", "buffers.data")])
            self.assertEqual((player / "buffers.data").read_text(), "the player's")
            self.assertEqual((player / "buf8.peaks").read_text(), "the player's peaks")
            self.assertTrue((root / norns.RIG_AUDIO / "kept-files.active" / "manifest.json").exists())

    def test_a_divergent_legacy_backup_cannot_overwrite_a_user_file(self):
        from pathlib import Path
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory() as home:
            root = Path(home)
            audio = root / norns.RIG_AUDIO
            audio.mkdir(parents=True)
            data = root / "data"
            data.mkdir()
            live, copy = data / "a", audio / "kept-a"
            copy.write_bytes(b"legacy original")
            live.write_bytes(b"legitimate newer file")
            (data / "not-a-directory").write_bytes(b"blocked")
            rig = SimpleNamespace(device=self.shell_device(home), out=home)
            for entries in ([("data", "a"), ("data/not-a-directory", "b")], [("data", "a")]):
                with self.assertRaises(norns.RigError):
                    norns.keep_files(rig, entries)
                self.assertEqual(live.read_bytes(), b"legitimate newer file")
                self.assertEqual(copy.read_bytes(), b"legacy original")

    def test_a_lost_completion_marker_after_atomic_restore_preserves_the_next_user_edit(self):
        import kept_file
        from pathlib import Path
        from unittest.mock import patch
        for present in (True, False):
            with self.subTest(present=present), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                live = root / "user"
                if present:
                    live.write_bytes(b"original")
                args = dict(token="a" * 32, owner=["host", folder], entries=[[folder, "user"]])
                kept_file.command(root, "prepare", args)
                kept_file.command(root, "activate", args)
                live.write_bytes(b"changed by workload")
                original_touch = Path.touch
                def fail_done(path, *args, **kwargs):
                    if path.name == "done-0":
                        raise OSError("failed completion record")
                    return original_touch(path, *args, **kwargs)
                request = dict(args, indices=[0], retain=False)
                with patch.object(Path, "touch", fail_done), self.assertRaisesRegex(OSError, "failed completion"):
                    kept_file.command(root, "restore", request)
                self.assertEqual(live.read_bytes() if live.exists() else None, b"original" if present else None)
                live.write_bytes(b"new user edit")
                kept_file.command(root, "restore", request)
                self.assertEqual(live.read_bytes(), b"new user edit")
                kept_file.command(root, "finish", args)

    def test_changed_live_file_after_a_failed_restore_rename_is_left_for_recovery(self):
        import kept_file
        from pathlib import Path
        from unittest.mock import patch
        for present in (True, False):
            with self.subTest(present=present), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                live = root / "user"
                if present:
                    live.write_bytes(b"original")
                args = dict(token="b" * 32, owner=["host", folder], entries=[[folder, "user"]])
                kept_file.command(root, "prepare", args)
                kept_file.command(root, "activate", args)
                live.write_bytes(b"workload")
                rename = os.replace
                def before_rename(source, target):
                    if Path(source) == live or Path(target) == live:
                        raise OSError("before rename")
                    return rename(source, target)
                request = dict(args, indices=[0], retain=False)
                with patch.object(os, "replace", before_rename), self.assertRaisesRegex(OSError, "before rename"):
                    kept_file.command(root, "restore", request)
                self.assertEqual(live.read_bytes(), b"workload")
                live.write_bytes(b"newer contents")
                with self.assertRaisesRegex(OSError, "changed after restore preparation"):
                    kept_file.command(root, "restore", request)
                self.assertEqual(live.read_bytes(), b"newer contents")
                self.assertTrue((root / "kept-files.active/manifest.json").is_file())

    def test_a_partial_copy_is_never_published_as_an_original(self):
        import kept_file
        from pathlib import Path
        from unittest.mock import patch
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            live, active = root / "live", root / "kept-files.active"
            args = dict(token="a"*32, owner=["test", folder], entries=[[folder, "live"]])
            live.write_bytes(b"original")
            def short_write(source, temporary):
                Path(temporary).write_bytes(b"or")
                raise OSError("no space")
            with patch.object(kept_file.shutil, "copy2", side_effect=short_write):
                with self.assertRaisesRegex(OSError, "no space"):
                    kept_file.command(root, "prepare", args)
            self.assertEqual(list(root.iterdir()), [live])
            kept_file.command(root, "prepare", args)
            kept_file.command(root, "activate", args)
            live.write_bytes(b"workload")
            with patch.object(kept_file.shutil, "copy2", side_effect=short_write):
                with self.assertRaisesRegex(OSError, "no space"):
                    kept_file.command(root, "restore", dict(args, indices=[0], retain=False))
            self.assertEqual(live.read_bytes(), b"workload")
            self.assertEqual((active / "0").read_bytes(), b"original")
            kept_file.command(root, "restore", dict(args, indices=[0], retain=False))
            self.assertEqual(live.read_bytes(), b"original")

    def test_callers_do_not_begin_workloads_or_apply_cpu_limits_after_an_unconfirmed_backup(self):
        from unittest.mock import Mock, patch
        rig = Mock()
        rig.device.lua.return_value = "rig-kept 230"
        rig.device.ssh.side_effect = norns.RigError("unconfirmed backup")
        rig.this_run.return_value = {"commit": "a" * 40}
        rig.status.return_value = {"tier": "high", "slot_seconds": 300}
        with patch.object(section1388.section7, "limit_cpus") as limit, patch.object(section1388, "long_300"), \
                patch.object(section1388.section3, "make_signals", return_value={"long": "long.wav"}), \
                patch.object(late, "saved_params"):
            for action, args in ((section4.begin, ()), (late.late_take, ()), (section1388.load_steps, ("600",)),
                                 (section1388.load_gaps, ("3", "600")), (section1388.load_steps_proof, ())):
                with self.subTest(action=action.__name__), self.assertRaisesRegex(norns.RigError, "unconfirmed backup"):
                    action(rig, *args)
            limit.assert_not_called()
        rig.report.assert_not_called()
        rig.listen.assert_not_called()
        rig.load_script.assert_not_called()
        rig.device.sc.assert_not_called()

    def test_the_steps_keep_and_put_back_through_the_one_helper_and_one_rig_audio(self):
        for name in sorted(os.listdir(HERE)):
            if not name.endswith(".py") or name in ("tests.py", "norns.py"):
                continue
            with open(os.path.join(HERE, name), encoding="utf-8") as handle:
                text = handle.read()
            self.assertIsNone(re.search(r'RIG_AUDIO = "', text), name)
            self.assertIsNone(re.search(r"^def (keep|keep_files|put_back|put_back_files)\(", text, re.M), name)

    def test_new_saves_are_removed_by_quoted_name(self):
        import section3

        class Fake:
            commands = []

            def ssh(self, command, timeout=60, check=True):
                self.commands.append(command)
                if command.startswith("ls"):
                    return "dust/audio/strata/x-buf1.wav\ndust/audio/strata/it's a-buf8.wav\n"
                return ""

        class Rig:
            device = Fake()
        made = section3.remove_new_saves(Rig, {"dust/audio/strata/x-buf1.wav"})
        self.assertEqual(made, ["dust/audio/strata/it's a-buf8.wav"])
        self.assertEqual(Rig.device.commands[-1], "rm -f -- 'dust/audio/strata/it'\"'\"'s a-buf8.wav'")


class Portable(unittest.TestCase):
    """The rig runs from a checkout alone: the host, the user and the output folder are settings."""

    def test_the_user_is_a_setting_with_norns_own_user_as_its_default(self):
        old = os.environ.pop("STRATA_NORNS_USER", None)
        try:
            self.assertEqual(norns.Device("device.invalid").target, "we@device.invalid")
            self.assertEqual(norns.home(), "/home/we")
            os.environ["STRATA_NORNS_USER"] = "pi"
            self.assertEqual(norns.Device("device.invalid").target, "pi@device.invalid")
            self.assertEqual(norns.home(), "/home/pi")
            for host in ("device.invalid\n", "-x", "a b"):
                with self.assertRaises(norns.RigError, msg=repr(host)):
                    norns.Device(host)
            for bad in ("-oProxy", "we\n", "we\nx"):
                os.environ["STRATA_NORNS_USER"] = bad
                with self.assertRaises(norns.RigError, msg=repr(bad)):
                    norns.Device("device.invalid")
        finally:
            os.environ.pop("STRATA_NORNS_USER", None)
            if old is not None:
                os.environ["STRATA_NORNS_USER"] = old

    def test_the_lingering_check_and_its_advice_name_the_user_set(self):
        old = os.environ.pop("STRATA_NORNS_USER", None)

        class Fake:
            def __init__(self):
                self.commands = []

            def ssh(self, command, timeout=60, check=True):
                self.commands.append(command)
                return (0, "Linger=no") if not check else "Linger=no"
        try:
            os.environ["STRATA_NORNS_USER"] = "pi"
            fake = Fake()
            found = startup.linger_check(fake)
            self.assertIn("show-user pi ", fake.commands[0])
            self.assertFalse(found["ok"])
            self.assertIn("enable-linger pi", found["advice"])
            self.assertIn("for pi", found["name"])
        finally:
            os.environ.pop("STRATA_NORNS_USER", None)
            if old is not None:
                os.environ["STRATA_NORNS_USER"] = old

    def test_the_notes_step_table_names_every_step_and_no_other(self):
        with open(os.path.join(NOTES), encoding="utf-8") as handle:
            text = handle.read()
        table = text.split("### Steps", 1)[1].split("\n\n", 3)[2]
        named = re.findall(r"^\| `([a-z0-9_]+)` \|", table, re.M)
        self.assertEqual(sorted(named), sorted(sections.STEPS))
        self.assertEqual(len(named), len(set(named)))
        for step in sections.OFFLINE:
            self.assertRegex(table, r"\| `%s` \|[^\n]*\| Offline" % step)

    def test_the_notes_say_which_steps_need_the_window_and_run_them_inside_it(self):
        # #2120: the Steps table marks every step that runs only inside the set-aside window (sections.WINDOWED,
        # the two that check it themselves, and restore, which closes it) "Window", and every step that sets the
        # player's folder aside itself (sections.OPENS_WINDOW) "No window"; the session order runs each where its
        # need holds: first_run opens the window, the windowed steps and the soak run inside it, restore closes it,
        # and the steps that open their own window come after it (round 1: they refused with the window open)
        with open(os.path.join(NOTES), encoding="utf-8") as handle:
            text = handle.read()
        table = text.split("### Steps", 1)[1].split("\n\n", 3)[2]
        rows = dict(re.findall(r"^\| `([a-z0-9_]+)` \|(?:[^|\n]|\\\|)*\| ([^\n]*)$", table, re.M))
        self.assertEqual(set(rows), set(sections.STEPS))
        needs = sections.WINDOWED | {"transients_time", "proof5", "restore"}
        self.assertFalse(needs & sections.OPENS_WINDOW)
        for step in sorted(rows):
            self.assertEqual(rows[step].startswith("Window"), step in needs, "%s: %s" % (step, rows[step]))
            self.assertEqual(rows[step].startswith("No window"), step in sections.OPENS_WINDOW,
                             "%s: %s" % (step, rows[step]))
        order = text.split("## Running it from a checkout", 1)[1].split("\n## ", 1)[0]
        opened = order.index("`step first_run` opens the set-aside window")
        closed = order.index("`step restore` closes the set-aside window")
        self.assertLess(opened, closed)

        def mentions(step):
            return [found.start() for found in re.finditer(r"`(?:rig\.sh )?step %s\b" % step, order)]
        for step in sorted(needs - {"restore"}):
            for at in mentions(step):
                self.assertTrue(opened < at < closed, "%s is run outside the window" % step)
        for found in re.finditer(r"`rig\.sh soak\b", order):
            self.assertTrue(opened < found.start() < closed, "the soak is run outside the window")
        self.assertTrue(all(at <= opened for at in mentions("first_run")), "first_run is run after the window opens")
        for step in sorted(sections.OPENS_WINDOW - {"first_run"}):
            self.assertTrue(mentions(step), "%s is not in the order" % step)
            for at in mentions(step):
                self.assertGreater(at, closed, "%s is run with the window open" % step)
        self.assertTrue(mentions("proof6"))

    def test_no_rig_file_names_a_host_a_home_or_a_workstation_path(self):
        for name in sorted(os.listdir(HERE)):
            if not name.endswith((".py", ".sh", ".lua", ".scd")) or name == "tests.py":
                continue
            with open(os.path.join(HERE, name), encoding="utf-8") as handle:
                text = handle.read()
            for pattern in (r"/home/we\b", r"norns\.local", r"\.superpowers", r"/tmp/claude", r"\bsethbc\b"):
                self.assertIsNone(re.search(pattern, text), "%s names %s" % (name, pattern))

    def test_the_pixel_comparison_refuses_without_norns_font_and_reads_the_setting(self):
        import rig as rigmod
        old = os.environ.pop("STRATA_NORNS_FONT", None)
        try:
            with tempfile.TemporaryDirectory() as folder:
                r = rigmod.Rig("device.invalid", folder)
                asked = []
                r.report = lambda *a, **k: asked.append(a)
                missing = os.path.join(folder, "no-such.ttf")
                os.environ["STRATA_NORNS_FONT"] = missing
                self.assertEqual(rigmod.norns_font(), missing)
                with self.assertRaises(norns.RigError) as caught:
                    r.capture("main", "L10")
                self.assertIn(missing, str(caught.exception))
                self.assertIn("STRATA_NORNS_FONT", str(caught.exception))
                self.assertEqual(asked, [])  # refused before the device is asked for a frame
                del os.environ["STRATA_NORNS_FONT"]
                self.assertTrue(rigmod.norns_font().endswith(os.path.join("src", "norns", "resources", "norns.ttf")))
        finally:
            os.environ.pop("STRATA_NORNS_FONT", None)
            if old is not None:
                os.environ["STRATA_NORNS_FONT"] = old

    def test_an_output_folder_inside_the_checkout_is_refused(self):
        import rig as rigmod
        inside = os.path.join(rigmod.REPO, "rig-out-test")
        self.assertFalse(os.path.exists(inside), "a leftover in the checkout: remove it by hand")
        saved = sys.argv
        try:
            sys.argv = ["rig.py", "--host", "device.invalid", "--out", inside, "results"]
            with self.assertRaises(SystemExit):
                rigmod.main()
        finally:
            sys.argv = saved
        self.assertFalse(os.path.exists(inside))

    def test_a_results_path_inside_the_checkout_is_refused(self):
        import rig as rigmod
        inside = os.path.join(rigmod.REPO, "rig-results-test.md")
        self.assertFalse(os.path.exists(inside), "a leftover in the checkout: remove it by hand")
        saved = sys.argv
        with tempfile.TemporaryDirectory() as folder:
            try:
                sys.argv = ["rig.py", "--host", "device.invalid", "--out", folder, "--results", inside, "results"]
                with self.assertRaises(SystemExit):
                    rigmod.main()
            finally:
                sys.argv = saved
        self.assertFalse(os.path.exists(inside))

    def test_results_go_beside_the_evidence_unless_a_path_is_given(self):
        import rig as rigmod
        with tempfile.TemporaryDirectory() as folder:
            r = rigmod.Rig("device.invalid", folder)
            self.assertEqual(r.results_path, os.path.join(os.path.abspath(folder), "RESULTS.md"))
            r.write_results()
            self.assertTrue(os.path.exists(os.path.join(folder, "RESULTS.md")))


def judge_thresholds():
    """judge.py's thresholds: its upper-case module constants that are numbers or tuples of numbers, and the
    commits each fix is judged at (FIX_<issue>_COMMITS)."""
    out = {}
    for name, value in vars(judge).items():
        if not re.match(r"^[A-Z][A-Z0-9_]*$", name) or isinstance(value, bool):
            continue
        if isinstance(value, (int, float)) or (isinstance(value, tuple) and value
                                                and all(isinstance(v, (int, float)) for v in value)) or (
                re.match(r"^FIX_\d+_COMMITS$", name) and isinstance(value, tuple)):
            out[name] = list(value) if isinstance(value, tuple) else value
    return out


NOTES = os.path.join(HERE, "..", "..", "docs", "notes", "test-harness", "device-rig.md")


def measure_thresholds():
    """wavmeasure's and consoles' rules: their upper-case numeric module
    constants and each public function's numeric defaults, by
    `module.NAME` and `module.function.argument`."""
    import inspect
    out = {}
    for module in (wm, consoles):
        for name, value in vars(module).items():
            if re.match(r"^[A-Z][A-Z0-9_]*$", name) and isinstance(value, (int, float)) and not isinstance(value, bool):
                out["%s.%s" % (module.__name__, name)] = value
            elif inspect.isfunction(value) and value.__module__ == module.__name__ and not name.startswith("_"):
                for argument in inspect.signature(value).parameters.values():
                    default = argument.default
                    if isinstance(default, (int, float)) and not isinstance(default, bool):
                        out["%s.%s.%s" % (module.__name__, name, argument.name)] = default
    return out


def all_thresholds():
    return dict(judge_thresholds(), **measure_thresholds())


def pinned_thresholds():
    with open(os.path.join(FIXTURES, "thresholds.json"), encoding="utf-8") as handle:
        return json.load(handle)


RULE_LOG = os.path.join(HERE, "rule-changes.md")


def read_rule_log():
    """test/device/rule-changes.md's rows: | date | rule | old | new | reason | proof rerun |."""
    import ast
    rows = []
    with open(RULE_LOG, encoding="utf-8") as handle:
        for line in handle:
            cells = [c.strip() for c in line.strip().strip("|").split("|")]
            if len(cells) != 6 or not re.match(r"^\d{4}-\d{2}-\d{2}$", cells[0]):
                continue

            def value(text):
                text = text.strip("`")
                if text in ("none", "-"):
                    return None
                try:
                    found = ast.literal_eval(text)
                except (ValueError, SyntaxError):
                    return text
                return list(found) if isinstance(found, tuple) else found
            rows.append({"rule": cells[1].strip("`"), "old": value(cells[2]), "new": value(cells[3]),
                         "reason": cells[4], "proof": cells[5]})
    return rows


def rule_log_problems(current, pinned, log):
    """Each threshold must equal its pinned value, or the new value of the
    last log entry naming it; each entry's old value must be the value
    before it, and each entry needs a reason and a proof rerun."""
    problems, value = [], dict(pinned)
    for row in log:
        if not row["reason"] or not row["proof"]:
            problems.append("%s: an entry with no reason or no proof rerun" % row["rule"])
        if row["rule"] in current or row["rule"] in pinned:
            if row["old"] != value.get(row["rule"]):
                problems.append("%s: logged from %r, but it was %r" % (row["rule"], row["old"], value.get(row["rule"])))
            value[row["rule"]] = row["new"]
    for name in sorted(set(current) | set(value)):
        if current.get(name) != value.get(name):
            problems.append("%s is %r, its pinned or last logged value %r: log the change in "
                            "test/device/rule-changes.md" % (name, current.get(name), value.get(name)))
    return problems


# The rig's functions that may write by a name of their own: the bookkeeping
# rewritten on purpose (verdicts.json, recurrences.json, RESULTS.md, rig.log,
# the publish copy, expected.json), the helper itself, and library functions
# whose callers give the path (their calls are checked as writes instead)
# The rig.verdict calls whose item is a variable, by file: (the variable, the items it takes)
VERDICTS_BY_VARIABLE = {
    "section4.py": [("item", ("4.1", "4.2", "4.3"))],
    "section8_timing.py": [("item", ("8.3", "8.5"))],
    "landing10.py": [("issue", ("#1377", "#1380"))],                     # pixels: for issue in (...)
    "section16.py": [("item", ("16.1", "16.2")), ("item", ("16.3", "16.4", "16.5"))],
    "section17.py": [("item", ("17.4", "17.6", "17.7"))],                # judge_each_set: judge.each_set's items
    "section7.py": [("item", ("7.2", "7.3", "7.4", "17.10"))],           # finish: cm3's and halo's items
}
EVIDENCE_WRITERS_ALLOWED = {
    "kept_file.py": {"publish", "command", "restore_one"},  # remote originals and their transaction manifest
    "norns.py": {"keep_files", "file_workload_phase"},  # the host journal for a verified backup and its workload
    "rig.py": {"Rig.log", "Rig.write_json_atomic", "Rig.write_results", "Rig.publish", "new_evidence",
               "keep_earlier", "Rig.write_evidence"},
    "screens.py": {"write_png", "side_by_side", "lua_screen_output", "main"},
    "wavmeasure.py": {"write_wav", "main"},
    "consoles.py": {"Listener.run"},
    "results.py": {"main"},
}
# A call that writes a file, and which of its arguments names it
EVIDENCE_SINKS = {"fetch": 1, "write_png": 0, "side_by_side": 0, "write_wav": 0, "copy": 1, "copy2": 1,
                  "Listener": 2}
EVIDENCE_MOVES = {"replace": "os", "rename": "os", "move": "shutil"}
# The output folder's bookkeeping, rewritten in place by write_json_atomic (no run's evidence)
EVIDENCE_BOOKKEEPING = {"verdicts.json", "recurrences.json", "runs.json", "evidence-ids.json", "expected.json", "outside-original.json",
                        "header-notes.json", "tier-original.json", "proof5-owner.json"}


def evidence_write_problems(sources=None):
    """Every write of a file in the rig's modules whose path does not come
    from new_evidence or evidence_path (directly, through a name assigned
    from one in the same function, or joined under one): file:line each."""
    import ast
    if sources is None:
        sources = {}
        for name in sorted(os.listdir(HERE)):
            if name.endswith(".py") and name != "tests.py":
                with open(os.path.join(HERE, name), encoding="utf-8") as handle:
                    sources[name] = handle.read()

    def called(node):
        func = node.func
        return func.attr if isinstance(func, ast.Attribute) else func.id if isinstance(func, ast.Name) else None

    def fresh(node, names):
        if isinstance(node, ast.Call) and called(node) in ("new_evidence", "evidence_path"):
            return True
        if isinstance(node, ast.Name) and node.id in names:
            return True
        if isinstance(node, ast.Call) and called(node) == "join" and node.args:
            return fresh(node.args[0], names)
        return False

    problems = []
    constants = {}

    def visit(function, file, qualified):
        names = set()
        for node in ast.walk(function):
            if isinstance(node, ast.Assign) and fresh(node.value, names):
                names.update(t.id for t in node.targets if isinstance(t, ast.Name))
        if qualified in EVIDENCE_WRITERS_ALLOWED.get(file, ()):
            return
        for node in ast.walk(function):
            if not isinstance(node, ast.Call):
                continue
            name, path = called(node), None
            if name == "open" and isinstance(node.func, ast.Name) and node.args:
                mode = node.args[1] if len(node.args) > 1 else next(
                    (k.value for k in node.keywords if k.arg == "mode"), None)
                if isinstance(mode, ast.Constant) and set(str(mode.value)) & set("wax"):
                    path = node.args[0]
            elif name in EVIDENCE_MOVES:
                owner = node.func.value if isinstance(node.func, ast.Attribute) else None
                if isinstance(owner, ast.Name) and owner.id == EVIDENCE_MOVES[name] and len(node.args) > 1:
                    path = node.args[1]  # os.replace, os.rename, shutil.move: the destination (never str.replace)
            elif name in EVIDENCE_SINKS and len(node.args) > EVIDENCE_SINKS[name]:
                path = node.args[EVIDENCE_SINKS[name]]
            elif name in ("write_text", "write_bytes") and isinstance(node.func, ast.Attribute):
                path = node.func.value
            elif name == "write_json_atomic" and node.args:
                target = node.args[0]
                value = target.value if isinstance(target, ast.Constant) else constants.get(file, {}).get(
                    getattr(target, "id", None))
                if value not in EVIDENCE_BOOKKEEPING:
                    problems.append("%s:%d writes %s, no bookkeeping file, through write_json_atomic" % (
                        file, node.lineno, ast.unparse(target)))
                continue
            if path is not None and not fresh(path, names):
                problems.append("%s:%d writes %s by a name of its own" % (file, node.lineno, ast.unparse(path)))

    for file, text in sorted(sources.items()):
        tree = ast.parse(text)
        constants[file] = {t.id: node.value.value for node in tree.body if isinstance(node, ast.Assign)
                           and isinstance(node.value, ast.Constant) for t in node.targets if isinstance(t, ast.Name)}
        for node in tree.body:
            if isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
                visit(node, file, node.name)
            elif isinstance(node, ast.ClassDef):
                for item in node.body:
                    if isinstance(item, (ast.FunctionDef, ast.AsyncFunctionDef)):
                        visit(item, file, node.name + "." + item.name)
    return sorted(set(problems), key=lambda p: (p.split(":")[0], int(p.split(":")[1].split()[0])))


def landing_number(name):
    found = re.search(r"\.bak(?:\.(\d))?$", name)
    return int(found.group(1) or 1)


class VoicePresetRoundTrip(unittest.TestCase):
    def fixture(self):
        name = "P123456"
        sound = lambda hz: {"type": "wave", "values": {"freq": hz, "pan": 0.12}}
        snap = lambda hz, label: {"active": True, "voice": 1, "source": 1,
                                  "sound": sound(hz), "name": label}
        observations = {"slot": 4, "preset": name, "voice": 1, "empty": "04 --",
                        "entry": "preset 04 name", "typed": name, "saved": name,
                        "listed": "04 " + name, "fresh": True, "restored": True,
                        "stored_sound": sound(440), "before": snap(220, ""), "pre_load": snap(220, ""), "loaded": snap(440, name),
                        "undone": snap(220, ""), "load_at": 51, "undo_at": 53}
        observations["audio"] = {phase: {"hz": hz, "db": -25, "seconds": 1.0}
                                 for phase, hz in (("before", 220), ("loaded", 440), ("undone", 220))}
        return observations

    def test_measure_waits_for_both_startups_and_the_last_releasing_node(self):
        from unittest.mock import Mock, patch
        import section13
        now, reload_at, stopped_at = 0, 0, None
        preparations = []

        def advance(seconds):
            nonlocal now
            now += seconds

        def restart():
            nonlocal reload_at, stopped_at
            reload_at, stopped_at = now, None

        def stop(rig):
            nonlocal stopped_at
            # A stop before the delayed voice starts cannot release it.
            if now >= reload_at + 0.5:
                stopped_at = now

        def tree(rig):
            names = ["strataVoiceMix"] * 7
            if now >= reload_at + 0.5 and (stopped_at is None or now < stopped_at + 10):
                names.append("strataFM")
            if stopped_at is not None and now < stopped_at + 10.2:
                names.append("strataGrainRing")
            return {"root": 10, "reply": "/g_queryTree.reply 0 10 %d " % len(names) +
                    " ".join("%d -1 %s" % (20+i, name) for i, name in enumerate(names))}

        def prepare(rig, command):
            preparations.append(now - reload_at)
            self.assertGreaterEqual(preparations[-1], 10.7, "startup V2 can still sound")
            if "prepare(220" in command:
                raise StopIteration("both normal preparations reached")

        rig = Mock()
        def observe(expr, **kwargs):
            if expr == "STARTUP.clock==nil":
                return "true" if now >= reload_at + 0.5 else "false"
            if "waiting()" in expr:
                return "0"
            return "true"
        rig.device.lua_value.side_effect = observe
        rig.device.sc_value.return_value = "strataWave strataFM END"
        rig.load_script.side_effect = restart
        with patch.object(section13.time, "sleep", side_effect=advance), \
                patch.object(section13.time, "monotonic", side_effect=lambda: now), \
                patch.object(section13.late, "quiet_strata", side_effect=stop), \
                patch.object(section16, "live_tree", side_effect=tree), \
                patch.object(section16, "lua_action", side_effect=prepare), \
                patch.object(section13, "read", return_value={}), patch.object(section13, "install"):
            with self.assertRaisesRegex(StopIteration, "both normal preparations reached"):
                section13.measure(rig, {"preset": "P123456", "slot": 1}, "trial")
        self.assertEqual(len(preparations), 2)

    def test_preset_isolation_refuses_incomplete_or_unsettled_observations(self):
        from unittest.mock import Mock, patch
        import section13
        stages = " ".join("%d -1 strataVoiceMix" % i for i in range(21,28))
        healthy = "/g_queryTree.reply 0 10 7 " + stages
        for startup, queued, raw, error in (
                ("false", "0", healthy, "startup did not finish"),
                ("nil", "0", healthy, "unreadable Strata startup"),
                ("true", "1", healthy, "did not drain"),
                ("true", "0", healthy.replace("0 10 ", "0 12 "), "seven-stage"),
                ("true", "0", healthy.replace("0 10 7", "0 10 8"), "seven-stage"),
                ("true", "0", healthy.replace("0 10 7", "0 10 8") + " 39 -1 strataWave", "did not drain")):
            with self.subTest(error=error, raw=raw):
                rig, now = Mock(), [0]
                rig.device.lua_value.side_effect = lambda expr, **kw: startup if "STARTUP" in expr else queued
                rig.device.sc_value.return_value = "strataWave strataFM END"
                with patch.object(section13.time, "monotonic", side_effect=lambda: now[0]), \
                        patch.object(section13.time, "sleep", side_effect=lambda s: now.__setitem__(0, now[0] + s)), \
                        patch.object(section13.late, "quiet_strata"), \
                        patch.object(section16, "live_tree", return_value={"root": 10, "reply": raw}), \
                        patch.object(section16, "lua_action") as action:
                    with self.assertRaisesRegex(norns.RigError, error):
                        section13.measure(rig, {"slot": 1, "preset": "P123456"}, "trial")
                    action.assert_not_called()
                self.assertLess(now[0], 26)

    def test_truncated_voice_registry_cannot_hide_a_releasing_saw(self):
        from unittest.mock import Mock, patch
        import section13
        rig = Mock()
        rig.device.lua_value.side_effect = lambda expr, **kw: "true" if "STARTUP" in expr else "0"
        # The socket ended after a complete name, before strataSaw and the final marker.
        rig.device.sc_value.return_value = "strataResonator strataFM strataFolder strataWave"
        tree = {"root": 10, "reply": "/g_queryTree.reply 0 10 8 " +
                " ".join("%d -1 strataVoiceMix" % i for i in range(21,28)) + " 42 -1 strataSaw"}
        with patch.object(section13.late, "quiet_strata"), patch.object(section16, "live_tree", return_value=tree):
            with self.assertRaisesRegex(norns.RigError, "voice definitions"):
                section13.quiet_for_preset(rig)

    def test_partial_last_node_name_is_not_a_quiet_engine_tree(self):
        from unittest.mock import Mock, patch
        import section13
        rig = Mock()
        rig.device.lua_value.side_effect = lambda expr, **kw: "true" if "STARTUP" in expr else "0"
        rig.device.sc_value.return_value = "strataWave strataSaw END"
        prefix = "10 /g_queryTree.reply 0 10 8 " + " ".join("%d -1 strataVoiceMix" % i for i in range(21,28))
        rig.device.sc.side_effect = lambda code, wait, until: until + prefix + " 42 -1 strataSa"
        with patch.object(section13.late, "quiet_strata"):
            with self.assertRaisesRegex(norns.RigError, "seven-stage"):
                section13.quiet_for_preset(rig)

    def test_complete_requires_normal_controls_restart_audio_and_real_undo(self):
        import section13
        out = self.fixture()
        self.assertEqual(section13.judge_roundtrip(out)[0], judge.PASSED)
        for key in ["entry", "typed", "fresh", "listed", "empty", "restored"]:
            with self.subTest(key=key):
                self.assertNotEqual(section13.judge_roundtrip(dict(out, **{key: None}))[0], judge.PASSED)
        for phase in ["before", "loaded", "undone"]:
            changed = self.fixture()
            changed[phase]["active"] = False
            self.assertEqual(section13.judge_roundtrip(changed)[0], judge.FAILED)
            changed = self.fixture()
            changed["audio"][phase]["hz"] = 330
            self.assertEqual(section13.judge_roundtrip(changed)[0], judge.FAILED)
        out["undone"]["sound"]["values"]["pan"] = -0.5
        self.assertEqual(section13.judge_roundtrip(out)[0], judge.FAILED)
        self.assertNotEqual(section13.judge_roundtrip(dict(self.fixture(), undo_at=56.001))[0], judge.PASSED)

    def test_drifting_voice_undo_uses_the_complete_sound_at_the_load_key(self):
        import section13
        out = self.fixture()
        out["before"]["sound"]["values"]["grain_pitch"] = 0.99963
        for sound in (out["stored_sound"], out["loaded"]["sound"]):
            sound["values"]["grain_pitch"] = 1
        for phase in ("pre_load", "undone"):
            out[phase]["sound"]["values"]["grain_pitch"] = 0.99510
        self.assertEqual(section13.judge_roundtrip(out)[0], judge.PASSED)
        out["undone"]["sound"]["values"]["grain_pitch"] = 0.99963
        self.assertEqual(section13.judge_roundtrip(out)[0], judge.FAILED)
        out["undone"]["sound"]["values"]["grain_pitch"] = 0.99510
        out["pre_load"]["name"] = "prior"
        self.assertEqual(section13.judge_roundtrip(out)[0], judge.FAILED)
        out["pre_load"] = None
        self.assertEqual(section13.judge_roundtrip(out)[0], judge.NOT_YET)
        del out["pre_load"]
        self.assertEqual(section13.judge_roundtrip(out)[0], judge.FAILED, "the old measured mismatch survives")
        out["before"] = out["undone"]
        self.assertEqual(section13.judge_roundtrip(out)[0], judge.NOT_YET, "old evidence lacks a K3 reference")

    def test_incomplete_or_wrong_voice_at_the_key_cannot_certify_undo(self):
        import section13
        out = self.fixture()
        del out["pre_load"]["sound"]["values"]["pan"]
        del out["undone"]["sound"]["values"]["pan"]
        self.assertEqual(section13.judge_roundtrip(out)[0], judge.NOT_YET)
        for key, wrong in (("voice", 2), ("active", False), ("source", 2)):
            out = self.fixture()
            out["pre_load"][key] = wrong
            self.assertEqual(section13.judge_roundtrip(out)[0], judge.FAILED)

    def test_undo_reports_observed_mismatches_and_missing_fields_independently(self):
        import section13
        for missing in ("voice", "active", "source", "name", "pan"):
            out = self.fixture()
            if missing == "pan":
                del out["pre_load"]["sound"]["values"]["pan"]
            else:
                del out["pre_load"][missing]
            with self.subTest(missing=missing):
                self.assertEqual(section13.judge_roundtrip(out)[0], judge.NOT_YET)
        out = self.fixture()
        for phase in ("before", "pre_load", "undone"):
            del out[phase]["sound"]["values"]["pan"]
        self.assertEqual(section13.judge_roundtrip(out)[0], judge.NOT_YET)
        out = self.fixture()
        del out["pre_load"]["name"]
        out["undone"]["sound"]["values"]["pan"] = -0.5
        self.assertEqual(section13.judge_roundtrip(out)[0], judge.FAILED)

    def test_restart_refuses_unrecoverable_audio_and_inflight_buffers(self):
        import section13
        import subprocess
        program = r"""
local b = {status="empty", pending_loads={}}
local gesture="empty"
local fill=0
params={get=function() return fill end}
local S = {constants={NUM_GESTURES=1}, lib={voice_presets={}, gestures={state=function() return gesture end}, buffers={
  start_reload_clocks={}, status=function() return b.status end, saving=function() return b.saving end
}}, buffers={b}}
rig={state=function() return S end, page=function() return "MAIN" end}
util={file_exists=function(path) return path=="/audio/loop.wav" end}
dofile(arg[1])
local ready=rig.preset_probe.check_restart
assert(type(ready)=="function", "missing restart preflight")
ready()
b.status="loaded"; b.loaded=true; b.take_unsaved=true
assert(not pcall(ready),"RAM-only take would be lost")
b.take_unsaved=false; b.path="/audio/missing.wav"
assert(not pcall(ready),"missing backing file")
b.path="/audio/loop.wav"; b.pending_loads={{number=1}}; ready()
b.saving=true; assert(not pcall(ready)); b.saving=false
b.status="loading"; assert(not pcall(ready)); b.status="unsettled"; assert(not pcall(ready))
b.status="empty"; b.awaiting_zero=true; assert(not pcall(ready)); b.awaiting_zero=false
for _,v in ipairs({"recording","playing"}) do gesture=v; assert(not pcall(ready)) end
gesture="stopped"; ready()
fill=1; assert(not pcall(ready)); fill=0
S.lib.buffers.start_reload_clocks[1]=10; assert(not pcall(ready)); S.lib.buffers.start_reload_clocks[1]=nil
b.pending_loads={}; rig.page=function() return "SEQ" end; assert(not pcall(ready))
"""
        done = subprocess.run(["lua", "-", section13.DRIVER], input=program, text=True, capture_output=True, timeout=10)
        self.assertEqual(done.returncode, 0, done.stderr)

    def test_restore_verifies_an_initially_absent_library_with_the_real_transaction(self):
        import section13
        from pathlib import Path
        from types import SimpleNamespace
        with tempfile.TemporaryDirectory() as home:
            root = Path(home)
            folder = root / section13.DATA
            folder.mkdir(parents=True)
            (root / norns.RIG_AUDIO).mkdir(parents=True)
            rig = SimpleNamespace(device=DeviceFiles().shell_device(home), out=home)
            kept = norns.keep_files(rig, [(section13.DATA, n) for n in section13.LIBRARY])
            (folder / "voices.data").write_text("only the trial wrote this file")
            out = {}
            section13.restore(rig, out, kept, None, {}, [], {})
            self.assertEqual(out, {"restored": True})
            self.assertEqual(list(folder.iterdir()), [])
            self.assertTrue(kept.finished)

    def test_failed_checksum_verification_retains_the_original_files(self):
        from unittest.mock import Mock, patch
        import section13
        out = {}
        with patch.object(norns, "put_back_files") as files, patch.object(section17, "data_sums", side_effect=OSError("unreadable")):
            section13.restore(Mock(), out, object(), None, {}, [], {})
        self.assertFalse(out["restored"])
        self.assertTrue(all(call.kwargs["retain_original"] for call in files.call_args_list))

    def test_disk_cleanup_runs_when_script_restore_fails_and_keeps_originals(self):
        from unittest.mock import Mock, patch
        import section13
        out, rig = {}, Mock()
        rig.load_script.side_effect = RuntimeError("lost restart reply")
        with patch.object(norns, "put_back_files") as files, patch.object(section16, "remove_case_files") as discard:
            section13.restore(rig, out, object(), "/private", {}, [], {"voice": 1, "cursor": 2})
        self.assertFalse(out["restored"])
        self.assertIn("lost restart reply", out["restore_error"])
        self.assertEqual([call.kwargs["retain_original"] for call in files.call_args_list], [True, True])
        discard.assert_not_called()

    def test_rejudge_requires_each_original_wav_and_detects_changed_sound(self):
        import hashlib
        import wave
        from pathlib import Path
        from types import SimpleNamespace
        import section13
        out=self.fixture()
        token = "123456" + "0"*26
        out["folder"] = "13/preset-" + token
        with tempfile.TemporaryDirectory() as temp:
            rig = SimpleNamespace(out=temp)
            folder=Path(temp, out["folder"])
            folder.mkdir(parents=True)
            paths=[]
            for phase,hz in zip(section13.PHASES, section13.HZ):
                path = folder / (token + "-" + phase + ".wav")
                with wave.open(str(path), "wb") as w:
                    w.setparams((2,2,48000,0,"NONE","not compressed"))
                    w.writeframes(b"".join(struct.pack("<hh", *(2 * [int(8000 * math.sin(i*hz*2*math.pi/48000))]))
                                           for i in range(48000)))
                out["audio"][phase] = section13.clip_summary(path)
                paths.append(path)
            self.assertEqual(section13.rejudge(rig, out)[0], judge.PASSED)
            paths[1].write_bytes(paths[0].read_bytes())
            self.assertEqual(section13.rejudge(rig, out)[0], judge.NOT_YET)
            out["audio"]["loaded"]["sha256"] = hashlib.sha256(paths[1].read_bytes()).hexdigest()
            self.assertEqual(section13.rejudge(rig, out)[0], judge.FAILED)
            paths[2].write_bytes(b"RIFF\x00\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01")
            out["audio"]["undone"]["sha256"] = hashlib.sha256(paths[2].read_bytes()).hexdigest()
            self.assertEqual(section13.rejudge(rig, out)[0], judge.FAILED)
            paths[2].unlink()
            self.assertEqual(section13.rejudge(rig, out)[0], judge.FAILED)

if __name__ == "__main__":
    unittest.main()
