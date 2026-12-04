import tempfile
import unittest
from pathlib import Path
from rig import new_evidence


class SlicedLink(unittest.TestCase):
    def test_peer_rows_have_to_cover_the_take_continuously_with_the_agreed_state(self):
        import sliced_link

        rows = [
            dict(host_s=10 + i * 0.1, playing=True, enabled=True, peers=1, bpm=90, quantum=4)
            for i in range(701)
        ]
        monitor = dict(began_s=10, ended_s=80, samples=7001, mismatches=0, max_gap_s=0.012, rows=rows)
        self.assertTrue(sliced_link.peer_coverage(monitor, 90, [11, 76]))
        for modified in (
            dict(monitor, rows=rows[:88] + rows[95:]),
            dict(monitor, mismatches=1),
            dict(monitor, rows=[dict(rows[0], bpm=120), *rows[1:]]),
        ):
            self.assertFalse(sliced_link.peer_coverage(modified, 90, [11, 76]))
        self.assertFalse(sliced_link.peer_coverage(monitor, 90, [11, 82]))

    def test_recording_receipts_are_confined_to_the_take_and_rehashed(self):
        import sliced_link
        import sliced_audio

        with tempfile.TemporaryDirectory() as td:
            folder = Path(td, "trial")
            folder.mkdir()
            path = new_evidence(folder / "first.wav")
            path.write_bytes(b"original")
            file = dict(name="first.wav", sha256=sliced_audio.digest(path), size=path.stat().st_size)
            self.assertEqual(sliced_link.verified_path(folder, file), path)
            for bad in (
                dict(file, name="../trial/first.wav"),
                dict(file, sha256="0" * 64),
                dict(file, size=1),
            ):
                with self.assertRaises(ValueError):
                    sliced_link.verified_path(folder, bad)
            path.write_bytes(b"replaced")
            with self.assertRaises(ValueError):
                sliced_link.verified_path(folder, file)

    def test_all_four_arms_required_and_eight_pitch_ids_checked_against_90_stretch(self):
        import sliced_link as s

        def arm(mode, bpm):
            steps = [
                dict(slice=i % 8 + 1, dominant_hz=400 * (0.75 if mode == "repitch" else 1))
                for i in range(2 * bpm)
            ]
            return dict(mode=mode, bpm=bpm, verdict="PASSED", channels=[dict(steps=steps), dict(steps=steps)])

        arms = [arm(mode, bpm) for mode, bpm in s.ARMS]
        self.assertEqual(s.combine_arms(arms)[0], "PASSED")
        self.assertEqual(s.combine_arms(arms[:-1])[0], "NOT YET")
        self.assertEqual(s.combine_arms([*arms[:-2], arms[0], arms[-1]])[0], "NOT YET")
        arms[-1]["channels"][1]["steps"][7]["dominant_hz"] = 400
        self.assertEqual(s.combine_arms(arms)[0], "FAILED")
        arms[0]["verdict"] = "FAILED"
        self.assertEqual(s.combine_arms(arms[:2])[0], "FAILED")

    def test_peer_monitor_retains_sampled_states_and_an_intervening_mismatch(self):
        import threading
        from unittest.mock import patch
        import link_peer

        peer = link_peer.Peer.__new__(link_peer.Peer)
        peer.condition, peer.monitors, peer.ended, peer.seq = threading.Condition(), [], False, 0
        state = dict(playing=True, enabled=True, peers=1, bpm=90, quantum=4, beat=20)
        with patch.object(link_peer.time, "monotonic", side_effect=[1, 1.01, 1.015, 1.03, 1.1, 1.11]):
            with self.assertRaises(RuntimeError):
                with peer.monitor(capture_rows=True, peers=1) as stats:
                    peer.observe(state)
                    peer.observe(dict(state, peers=0))
                    peer.observe(state)
                    peer.observe(state)
        self.assertEqual([r["peers"] for r in stats["rows"]], [1, 0, 1, 1])

    def test_archived_join_challenge_and_both_restorations_are_required(self):
        import sliced_link as s
        from copy import deepcopy

        def dev(bpm, peers, source="link"):
            return dict(bpm=bpm, peers=peers, source=source, quantum=4, beat=32.0)

        def peer(bpm, peers, enabled):
            return dict(bpm=bpm, peers=peers, enabled=enabled, quantum=4)

        record = dict(
            mode="sliced",
            capture="a" * 32,
            hardware="b" * 64,
            model="Raspberry Pi 4 Model B",
            commit="098bb448",
            binary_sha256="c" * 64,
            initial=dev(70, 0, "internal"),
            alone=peer(120, 0, True),
            detached=dict(device=dev(109, 0), peer=peer(120, 0, False)),
            device_to_peer=dict(device=dev(109, 1), peer=peer(109, 1, True)),
            peer_to_device=dict(device=dev(110, 1), peer=peer(110, 1, True)),
            left=dict(device=dev(110, 0), peer=peer(110, 0, False)),
            restored=True,
            fixture_restoration=dict(verified=True, files=True, instrument=True, capture_id="a" * 32),
            original_clock_params={
                "clock_source": 1,
                "clock_tempo": 70,
                "link_quantum": 4,
                "link_start_stop_sync": 1,
            },
        )
        record["final_clock_params"] = dict(record["original_clock_params"])
        self.assertTrue(s.qualified_run(record))
        for key in ("detached", "peer_to_device", "restored", "fixture_restoration", "original_clock_params"):
            broken = deepcopy(record)
            del broken[key]
            self.assertFalse(s.qualified_run(broken), key)
        self.assertFalse(s.qualified_run(dict(record, error="KeyboardInterrupt")))
        self.assertFalse(s.qualified_run(dict(record, model="Workstation")))
        self.assertFalse(s.qualified_run(dict(record, synthetic=True)))
        for field, value in (("files", False), ("instrument", False), ("capture_id", "b" * 32)):
            self.assertFalse(
                s.qualified_run(
                    dict(record, fixture_restoration=dict(record["fixture_restoration"], **{field: value}))
                )
            )
        record["peer_to_device"]["peer"]["bpm"] = 109
        self.assertFalse(s.qualified_run(record))

    def test_missing_or_late_launch_never_picks_a_new_downbeat(self):
        import sliced_link as s

        rows = [
            dict(launched=False, target_beat=24, beat=23.75, host_us=[900, 920], trial_id="abc"),
            dict(
                launched=True, target_beat=24, wake_beat=24.01, beat=24.03, host_us=[950, 990], trial_id="abc"
            ),
        ]
        self.assertEqual(s.launch_bounds(24, rows)["host_us"], [900, 990])
        for wrong in (
            rows[1:],
            rows[:1],
            [rows[0], dict(rows[1], trial_id="else")],
            [rows[0], dict(rows[1], target_beat=28)],
            [rows[0], dict(rows[1], host_us=[800, 850])],
        ):
            with self.assertRaises(ValueError):
                s.launch_bounds(24, wrong)

    def test_public_step_dispatches_sliced_mode_and_archives_a_failed_join_after_fixture_cleanup(self):
        import link_clock
        import types
        from unittest.mock import MagicMock, patch

        with tempfile.TemporaryDirectory() as out:
            import rig as rigmod

            rig = rigmod.Rig("offline.invalid", out)
            fixture = MagicMock()
            fixture.__enter__.return_value = fixture
            fixture.restoration = {"verified": True}
            module = types.SimpleNamespace(Fixture=MagicMock(return_value=fixture), recover=MagicMock())
            with (
                patch.dict("sys.modules", sliced_link_fixture=module),
                patch.object(link_clock, "link_binary", return_value="linkhut"),
                patch.object(link_clock, "run_clock", side_effect=ValueError("detached control failed")),
            ):
                with self.assertRaisesRegex(ValueError, "detached control failed"):
                    link_clock.link_clock(rig, "sliced")
            fixture.__exit__.assert_called_once()
            finals = list(Path(out).glob("12/sliced-link/*/final.json"))
            self.assertEqual(len(finals), 1)
            import json

            receipt = json.loads(finals[0].read_text())
            self.assertTrue(receipt["fixture_restoration"]["verified"])
            self.assertIn("detached control failed", receipt["error"])

    def test_offline_replay_with_missing_wavs_rejects_a_saved_passing_summary(self):
        import sliced_link as s
        import rig as rigmod

        with tempfile.TemporaryDirectory() as td:
            rig = rigmod.Rig("unreachable.invalid", td)
            capture = "a" * 32
            folder = "12/sliced-link/" + capture
            obj = dict(
                capture=capture,
                commit="098bb448",
                date="2026-12-04 09:00:00",
                mode="sliced",
                measured=dict(verdict="PASSED"),
                takes=[],
                source={"name": "source.wav", "sha256": s.SOURCE_SHA256},
            )
            path = rig.save_json(folder, "final", obj, run=obj)
            s.judgment(rig, path)
            row = rig.read_json("verdicts.json", {})["12.2"]
            self.assertEqual(row["verdict"], "NOT YET")
            self.assertIn(capture, row["evidence"])
            import rejudge

            rejudge.rejudge(rig, only=["12.2"])
            self.assertEqual(rig.read_json("verdicts.json", {})["12.2"]["evidence"], row["evidence"])

    def test_fully_observed_pitch_fault_remains_visible_beside_an_unrelated_timing_failure(self):
        import sliced_link as s

        rows = [dict(slice=i % 8 + 1, dominant_hz=400) for i in range(180)]
        stretch = dict(
            mode="stretch",
            bpm=90,
            verdict="FAILED",
            detail="one late onset",
            channels=[dict(steps=rows), dict(steps=rows)],
        )
        repitch = dict(
            mode="repitch", bpm=90, verdict="PASSED", channels=[dict(steps=rows), dict(steps=rows)]
        )
        verdict, text = s.combine_arms([stretch, repitch])
        self.assertEqual(verdict, "FAILED")
        self.assertIn("ratio", text)
        self.assertIn("late onset", text)

    def test_missing_workstation_binary_cannot_snapshot_or_quiet_an_idle_instrument(self):
        import link_clock
        import types
        from unittest.mock import MagicMock, patch
        import norns

        module = types.SimpleNamespace(Fixture=MagicMock(), recover=MagicMock())
        with (
            patch.dict("sys.modules", sliced_link_fixture=module),
            patch.dict("os.environ", STRATA_LINK_HUT=""),
        ):
            with self.assertRaisesRegex(norns.RigError, "STRATA_LINK_HUT"):
                link_clock.link_clock(MagicMock(), "sliced")
        module.Fixture.assert_not_called()

    def test_each_stretch_tempo_requires_its_complete_stereo_score(self):
        import sliced_link as s

        arms = []
        for mode, bpm in s.ARMS:
            steps = [
                dict(slice=i % 8 + 1, dominant_hz=300 if mode == "repitch" else 400) for i in range(2 * bpm)
            ]
            arms.append(dict(mode=mode, bpm=bpm, verdict="PASSED", channels=[dict(steps=steps)] * 2))
        arms[2]["channels"] = arms[2]["channels"][:1]
        self.assertEqual(s.combine_arms(arms)[0], "NOT YET")
        arms[2]["channels"].append(dict(steps=arms[2]["channels"][0]["steps"][:-1]))
        self.assertEqual(s.combine_arms(arms)[0], "NOT YET")

    def test_source_receipt_matches_the_capture_and_each_instrument_trial(self):
        import sliced_link as s

        source = dict(name="source.wav", sha256=s.SOURCE_SHA256)
        capture = "a" * 32
        path = "/test-audio/rig/sliced-link-" + capture + ".wav"
        loaded = dict(path=path, sha256=s.SOURCE_SHA256, frames=96000)
        take = dict(before=dict(capture_id=capture, path=path, trial_id="b" * 32, sha256=s.SOURCE_SHA256))
        self.assertTrue(s.owned_source(capture, source, loaded, take))
        for broken in (
            dict(loaded, path="/test-audio/other.wav"),
            dict(loaded, frames=9000),
            dict(loaded, sha256="c" * 64),
        ):
            self.assertFalse(s.owned_source(capture, source, broken, take))
        self.assertFalse(s.owned_source("c" * 32, source, loaded, take))

    def test_retained_launch_and_full_minute_must_belong_to_the_monitored_recording(self):
        import sliced_link as s

        common = dict(trial_id="x", target_beat=16, wake_beat=16)
        rows = [
            dict(common, host_s=11.9, host_us=[880000, 900000], launched=False),
            dict(common, host_s=12.0, host_us=[920000, 950000], launched=True),
            dict(common, host_s=72.2, host_us=[61100000, 61120000], launched=True),
        ]
        self.assertTrue(s.observed_minute(rows, [10, 80]))
        for broken in (
            [dict(rows[0], host_s=9), *rows[1:]],
            rows[:2],
            [*rows[:2], dict(rows[-1], host_s=81)],
            [rows[1], rows[0], rows[-1]],
        ):
            self.assertFalse(s.observed_minute(broken, [10, 80]))

    def test_optional_cm3_capture_cannot_displace_the_physical_pi4_result(self):
        import rig as rigmod
        import sliced_link as s
        from unittest.mock import patch

        with tempfile.TemporaryDirectory() as td:
            rig = rigmod.Rig("offline.invalid", td)

            def capture(board, ident, verdict, date):
                data = dict(
                    capture=ident * 32,
                    model=board,
                    hardware=ident * 64,
                    date=date,
                    commit="abc1234",
                    expected=verdict,
                )
                return rig.save_json("12/sliced-link/" + ident * 32, "final", data, run=data)

            cm3 = "Raspberry Pi Compute Module 3 Plus Rev 1.0"
            with patch.object(
                s, "evaluate", side_effect=lambda folder, data, run: (data["expected"], "observed", [])
            ):
                first = capture(cm3, "a", "PASSED", "2026-12-04 08:10")
                s.judgment(rig, first)
                self.assertEqual(rig.read_json("verdicts.json", {})["12.2"]["verdict"], "NOT YET")
                pi = capture("Raspberry Pi 4 Model B", "b", "PASSED", "2026-12-04 08:11")
                s.judgment(rig, pi)
                last = capture(cm3, "c", "FAILED", "2026-12-04 08:12")
                s.judgment(rig, last)
                row = rig.read_json("verdicts.json", {})["12.2"]
                self.assertEqual(row["verdict"], "PASSED")
                self.assertIn("b" * 32, row["evidence"])

    def test_a_channel_timing_fault_cannot_hide_a_missing_slice_on_its_sibling(self):
        import sliced_link as s
        from unittest.mock import patch

        for bad in (0, 1):

            def grid(ref, timeline, launch, bpm, ch):
                if ch == bad:
                    raise ValueError("wide clock")
                return [ch]

            def score(samples, rate, grid, **kwargs):
                return dict(verdict="FAILED", problems=["missing slice"], pending=[], steps=[])

            with (
                patch.object(s.sliced_audio, "score_grid", side_effect=grid),
                patch.object(s.sliced_audio, "score_channel", side_effect=score),
            ):
                rows = s.measure_channels([[], []], 48000, {}, object(), {}, 120, "stretch")
                self.assertEqual(rows[bad]["verdict"], "NOT YET")
                self.assertEqual(rows[1 - bad]["verdict"], "FAILED")
                self.assertIn("wide clock", str(rows[bad]["pending"]))

    def test_matching_hash_for_an_incomplete_wav_does_not_abort_its_other_arms(self):
        import sliced_audio
        import sliced_link as s

        with tempfile.TemporaryDirectory() as td:
            folder = Path(td)
            path = new_evidence(folder / "partial.wav")
            path.write_bytes(b"RIFF\x08\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x02\x00")
            receipt = dict(name=path.name, size=path.stat().st_size, sha256=sliced_audio.digest(path))
            with self.assertRaisesRegex(ValueError, "incomplete or malformed"):
                s.read_take_wav(folder, receipt, 3)

    def test_unreadable_finals_cannot_override_an_independently_measured_capture(self):
        from unittest.mock import patch
        import rig as rigmod
        import sliced_link as s

        with tempfile.TemporaryDirectory() as td:
            rig = rigmod.Rig("offline.invalid", td)
            capture = "b" * 32
            row = dict(capture=capture, model="Raspberry Pi 4 Model B", commit="abc1234",
                       hardware="c" * 64, date="2026-12-04 05:00")
            path = rig.save_json("12/sliced-link/" + capture, "final", row, run=row)
            for key, body in (("a", b'{"capture":'), ("c", b"[]"), ("d", b"\xff")):
                bad = new_evidence(Path(td, "12/sliced-link", key * 32, "final.json"))
                bad.parent.mkdir()
                bad.write_bytes(body)
            def measured(folder, data, run):
                self.assertEqual(folder.name, capture)
                return "FAILED", "right step 32", []
            with patch.object(s, "evaluate", side_effect=measured):
                s.judgment(rig)
            verdict = rig.read_json("verdicts.json", {})["12.2"]
            self.assertEqual((verdict["verdict"], verdict["capture_ids"]), ("FAILED", [capture]))
            self.assertEqual(Path(td, verdict["evidence"]), Path(path))
            Path(path).unlink()
            s.judgment(rig)
            verdict = rig.read_json("verdicts.json", {})["12.2"]
            self.assertEqual(verdict["verdict"], "NOT YET")
            self.assertFalse(verdict.get("capture_ids"))

    def test_only_unique_valid_take_ids_can_supply_measurements(self):
        from unittest.mock import patch
        import sliced_link as s

        folder = Path("b" * 32)
        source = dict(name="source.wav", sha256=s.SOURCE_SHA256)
        good = dict(id="c" * 32, mode="stretch", bpm=90)
        def measured(folder, take, source, loaded):
            self.assertEqual(take, good)
            return dict(mode="stretch", bpm=90, verdict="FAILED", detail="right step 32", channels=[])
        with (patch.object(s, "verified_path"), patch.object(s, "qualified_run", return_value=True),
              patch.object(s, "measure_arm", side_effect=measured)):
            def judge(takes):
                record = dict(capture=folder.name, source=source, takes=takes)
                return s.evaluate(folder, record, dict(capture=folder.name))
            duplicate = dict(id="d" * 32, mode="stretch", bpm=120)
            incomplete = [dict(mode="stretch", bpm=160), dict(id=[], mode=[], bpm={}), None,
                          duplicate, dict(duplicate, mode="repitch")]
            for takes in ([good, *incomplete], [*incomplete, good]):
                verdict, why, arms = judge(takes)
                self.assertEqual(verdict, "FAILED")
                self.assertIn("step 32", why)
                self.assertEqual(sum(arm["verdict"] == "FAILED" for arm in arms), 1)
            verdict, why, arms = judge([good, dict(id=good["id"]), *incomplete])
            self.assertEqual(verdict, "NOT YET")
            self.assertIn("duplicate", why)
            self.assertFalse(any(arm["verdict"] == "FAILED" for arm in arms))

    def test_unmeasured_take_cannot_displace_a_witnessed_paired_pitch_failure(self):
        import sliced_link as s

        steps = [dict(slice=i % 8 + 1, dominant_hz=400) for i in range(180)]
        def measured(mode):
            return dict(mode=mode, bpm=90, verdict="PASSED", channels=[dict(steps=steps)] * 2)
        pending = dict(mode="repitch", bpm=90, verdict="NOT YET", detail="missing take identity", channels=[])
        for takes in ([pending, measured("repitch")], [measured("repitch"), pending]):
            verdict, why = s.combine_arms([measured("stretch"), *takes])
            self.assertEqual(verdict, "FAILED")
            self.assertIn("ratio", why)
