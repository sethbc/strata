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

    def joined_capture(self):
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
        return record

    def test_archived_join_challenge_and_both_restorations_are_required(self):
        import sliced_link as s
        from copy import deepcopy

        def complete(data):
            return s.qualified_setup(data) and not s.cleanup_problems(data)
        record = self.joined_capture()
        self.assertTrue(complete(record))
        for key in ("detached", "peer_to_device", "restored", "fixture_restoration", "original_clock_params"):
            broken = deepcopy(record)
            del broken[key]
            self.assertFalse(complete(broken), key)
        self.assertFalse(complete(dict(record, error="KeyboardInterrupt")))
        self.assertFalse(complete(dict(record, model="Workstation")))
        self.assertFalse(complete(dict(record, synthetic=True)))
        for field, value in (("files", False), ("instrument", False), ("capture_id", "b" * 32)):
            self.assertFalse(
                complete(
                    dict(record, fixture_restoration=dict(record["fixture_restoration"], **{field: value}))
                )
            )
        record["peer_to_device"]["peer"]["bpm"] = 109
        self.assertFalse(complete(record))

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

    def test_a_live_capture_replaces_a_hand_override_only_when_12_2_rests_on_it(self):
        # review of #1800: a live CM3 capture leaves 12.2 judged on the Pi 4's saved capture: a rejudge, which
        # keeps a hand override; a live Pi 4 capture 12.2 is judged on replaces it
        import rig as rigmod
        import sliced_link as s
        from unittest.mock import patch

        with tempfile.TemporaryDirectory() as td:
            rig = rigmod.Rig("offline.invalid", td)

            def capture(board, ident, date):
                data = dict(capture=ident * 32, model=board, hardware=ident * 64, date=date, commit="abc1234")
                return rig.save_json("12/sliced-link/" + ident * 32, "final", data, run=data)

            with patch.object(s, "evaluate", side_effect=lambda folder, data, run: ("PASSED", "observed", [])):
                s.judgment(rig, capture("Raspberry Pi 4 Model B", "b", "2026-12-04 08:11"))
                rig.verdict("12.2", "FAILED", "heard at the device", "12/sliced-link/%s/final.json" % ("b" * 32),
                            override="by ear")
                typed = rig.read_json("verdicts.json", {})["12.2"]
                s.judgment(rig, capture("Raspberry Pi Compute Module 3 Plus Rev 1.0", "c", "2026-12-04 08:12"))
                self.assertEqual(rig.read_json("verdicts.json", {})["12.2"], typed)
                s.judgment(rig, capture("Raspberry Pi 4 Model B", "d", "2026-12-04 08:13"))
                row = rig.read_json("verdicts.json", {})["12.2"]
                self.assertNotIn("override", row)
                self.assertIn("d" * 32, row["evidence"])

    def test_12_2_comes_from_the_newest_pi4_build_alone(self):
        # #1806: an older build's pass never stands in for the newest build's NOT YET
        import rig as rigmod
        import sliced_link as s
        from unittest.mock import patch

        pi4 = "Raspberry Pi 4 Model B Rev 1.5"

        def capture(rig, ident, commit, date, expected):
            data = dict(capture=ident * 32, model=pi4, hardware="h" * 64, date=date, commit=commit, expected=expected)
            return rig.save_json("12/sliced-link/" + ident * 32, "final", data, run=data)

        def row(rig):
            entry = rig.read_json("verdicts.json", {})["12.2"]
            return entry["verdict"], entry["commit"]

        with patch.object(s, "evaluate", side_effect=lambda folder, data, run: (data["expected"], "observed", [])):
            for later, expected in (("NOT YET", ("NOT YET", "bbbbbbb")), ("FAILED", ("FAILED", "bbbbbbb")),
                                    ("PASSED", ("PASSED", "bbbbbbb"))):
                with self.subTest(later=later), tempfile.TemporaryDirectory() as td:
                    rig = rigmod.Rig("offline.invalid", td)
                    capture(rig, "a", "aaaaaaa", "2026-12-04 08:00", "PASSED")
                    s.judgment(rig)
                    self.assertEqual(row(rig), ("PASSED", "aaaaaaa"))
                    capture(rig, "b", "bbbbbbb", "2026-12-05 08:00", later)
                    s.judgment(rig)
                    self.assertEqual(row(rig), expected)
            # within the newest build, its own pass stands beside its later incomplete capture,
            # and its own failure wins over its later pass
            with tempfile.TemporaryDirectory() as td:
                rig = rigmod.Rig("offline.invalid", td)
                capture(rig, "a", "bbbbbbb", "2026-12-05 08:00", "PASSED")
                capture(rig, "b", "bbbbbbb", "2026-12-05 09:00", "NOT YET")
                s.judgment(rig)
                self.assertEqual(row(rig), ("PASSED", "bbbbbbb"))
                capture(rig, "c", "bbbbbbb", "2026-12-05 07:00", "FAILED")
                s.judgment(rig)
                self.assertEqual(row(rig), ("FAILED", "bbbbbbb"))

    def test_a_newer_capture_without_its_board_identity_never_lets_an_older_build_pass(self):
        # #2031: a run that failed before capture.json saves the stub final (commit, date, capture, mode, no
        # hardware or model); newer than every Pi 4 capture, it is the run's own evidence: FAILED when it
        # records the broken engine, else NOT YET, live and on a rejudge, never the older build's PASSED
        import rejudge
        import rig as rigmod
        import sliced_link as s
        from unittest.mock import patch

        pi4 = "Raspberry Pi 4 Model B Rev 1.5"
        broken = ["sclang", "Crone.engine is nil"]
        for recorded, expected in ((True, "FAILED"), (False, "NOT YET")):
            with self.subTest(recorded=recorded), tempfile.TemporaryDirectory() as td:
                rig = rigmod.Rig("offline.invalid", td)
                old = dict(capture="a" * 32, model=pi4, hardware="h" * 64, date="2026-12-04 08:00", commit="aaaaaaa")
                rig.save_json("12/sliced-link/" + "a" * 32, "final", old, run=old)
                real = s.evaluate
                with patch.object(s, "evaluate", side_effect=lambda f, data, run: (
                        ("PASSED", "observed", []) if data.get("capture") == "a" * 32 else real(f, data, run))):
                    s.judgment(rig)
                    self.assertEqual(rig.read_json("verdicts.json", {})["12.2"]["verdict"], "PASSED")
                    rig.engine_broken = tuple(broken) if recorded else None
                    stub = dict(commit="bbbbbbb", date="2026-12-05 08:00", capture="b" * 32, mode="sliced",
                                fixture_restoration={}, error="fixture failed")
                    if recorded:
                        stub["engine_broken"] = list(broken)
                    live = rig.save_json("12/sliced-link/" + "b" * 32, "final", stub, run={
                        k: stub.get(k) for k in ("commit", "date", "capture", "hardware", "model", "engine_broken")})
                    s.judgment(rig, live)
                    for replay in (False, True):
                        if replay:
                            rejudge.rejudge(rigmod.Rig("offline.invalid", td), only=["12.2"])
                        entry = rig.read_json("verdicts.json", {})["12.2"]
                        self.assertEqual((entry["verdict"], entry["commit"]), (expected, "bbbbbbb"), entry["what"])
                        self.assertIn("b" * 32, entry["evidence"])
                        self.assertIn("no board identity", entry["what"])
                        if recorded:
                            self.assertEqual(entry.get("engine_broken"), broken)
                            self.assertIn("Crone.engine is nil", entry["what"])
                # a capture without identity older than the Pi 4 capture leaves the Pi 4 build's verdict
                with patch.object(s, "evaluate", side_effect=lambda f, data, run: (
                        ("PASSED", "observed", []) if data.get("capture") == "c" * 32 else real(f, data, run))):
                    new = dict(old, capture="c" * 32, date="2026-12-06 08:00", commit="ccccccc")
                    rig.engine_broken = None
                    s.judgment(rig, rig.save_json("12/sliced-link/" + "c" * 32, "final", new, run=new))
                    entry = rig.read_json("verdicts.json", {})["12.2"]
                    self.assertEqual((entry["verdict"], entry["commit"]), ("PASSED", "ccccccc"), entry["what"])

    def test_a_capture_that_saw_the_engine_break_fails_and_keeps_it_across_a_rejudge(self):
        # #1806: as #1612 and #1674 require of their groups
        import rejudge
        import rig as rigmod
        import sliced_link as s
        from unittest.mock import patch

        broken = ["sclang", "Crone.engine is nil"]
        record = dict(self.joined_capture(), date="2026-12-05 08:00", engine_broken=broken)
        folder = Path(record["capture"])
        verdict, what, _ = s.evaluate(folder, record, record)
        self.assertEqual(verdict, "FAILED", what)
        self.assertIn("engine broken during the capture: sclang (Crone.engine is nil)", what)
        self.assertEqual(s.evaluate(folder, record, dict(record, date="other"))[0], "NOT YET")
        with tempfile.TemporaryDirectory() as td:
            rig = rigmod.Rig("offline.invalid", td)
            old = dict(self.joined_capture(), capture="d" * 32, commit="aaaaaaa", date="2026-12-04 08:00")
            old["fixture_restoration"] = dict(old["fixture_restoration"], capture_id="d" * 32)
            rig.save_json("12/sliced-link/" + "d" * 32, "final", old, run=old)
            real = s.evaluate
            with patch.object(s, "evaluate", side_effect=lambda f, data, run: (
                    ("PASSED", "observed", []) if data["capture"] == "d" * 32 else real(f, data, run))):
                s.judgment(rig)
                self.assertEqual(rig.read_json("verdicts.json", {})["12.2"]["verdict"], "PASSED")
                rig.engine_broken = tuple(broken)
                live = rig.save_json("12/sliced-link/" + record["capture"], "final", record, run=record)
                s.judgment(rig, live)
                for replay in (False, True):
                    if replay:
                        rejudge.rejudge(rigmod.Rig("offline.invalid", td), only=["12.2"])
                    entry = rig.read_json("verdicts.json", {})["12.2"]
                    self.assertEqual((entry["verdict"], entry["commit"]), ("FAILED", record["commit"]), replay)
                    self.assertEqual(entry.get("engine_broken"), broken)
                    self.assertIn(record["capture"], entry["evidence"])

    def test_a_stub_in_the_newest_pi4_capture_s_minute_counts_as_newer_and_a_cm3_break_leaves_the_pi4_row(self):
        # #2031, review round 1: two mutations no test caught. A stub dated the same minute as the newest Pi 4
        # capture cannot be shown older, so 12.2 rests on it; and the row keeps the chosen capture's own probe,
        # never the run's (a live CM3 run whose engine broke is not the Pi 4's evidence: the controller's ruling)
        import rig as rigmod
        import sliced_link as s
        from unittest.mock import patch

        pi4, cm3 = "Raspberry Pi 4 Model B Rev 1.5", "Raspberry Pi Compute Module 3 Plus Rev 1.0"
        broken = ["sclang", "Crone.engine is nil"]
        with patch.object(s, "evaluate", side_effect=lambda f, data, run: (
                ("PASSED", "observed", []) if data.get("model") == pi4 else ("NOT YET", "no capture", []))):
            with tempfile.TemporaryDirectory() as td:
                rig = rigmod.Rig("offline.invalid", td)
                old = dict(capture="a" * 32, model=pi4, hardware="h" * 64, date="2026-12-04 08:00", commit="aaaaaaa")
                rig.save_json("12/sliced-link/" + "a" * 32, "final", old, run=old)
                stub = dict(commit="bbbbbbb", date="2026-12-04 08:00", capture="b" * 32, mode="sliced")
                live = rig.save_json("12/sliced-link/" + "b" * 32, "final", stub, run=stub)
                s.judgment(rig, live)
                entry = rig.read_json("verdicts.json", {})["12.2"]
                self.assertEqual((entry["verdict"], entry["commit"]), ("NOT YET", "bbbbbbb"), entry["what"])
            with tempfile.TemporaryDirectory() as td:
                rig = rigmod.Rig("offline.invalid", td)
                rig.save_json("12/sliced-link/" + "a" * 32, "final", old, run=old)
                s.judgment(rig)
                rig.engine_broken = tuple(broken)
                board = dict(capture="c" * 32, model=cm3, hardware="c" * 64, date="2026-12-05 08:00",
                             commit="ccccccc", engine_broken=list(broken))
                s.judgment(rig, rig.save_json("12/sliced-link/" + "c" * 32, "final", board, run=board))
                entry = rig.read_json("verdicts.json", {})["12.2"]
                self.assertEqual((entry["verdict"], entry["commit"]), ("PASSED", "aaaaaaa"), entry["what"])
                self.assertNotIn("engine_broken", entry)

    def test_an_unreadable_newer_final_is_dated_by_its_run_and_never_lets_an_older_build_pass(self):
        # #2031, review round 1: save_json is a plain write, so a stub final.json can be truncated or empty;
        # runs.json still holds the run's commit, date and broken engine
        import rejudge
        import rig as rigmod
        import sliced_link as s
        from unittest.mock import patch

        pi4 = "Raspberry Pi 4 Model B Rev 1.5"
        broken = ["sclang", "Crone.engine is nil"]
        for body in ('{"commit": "bbbbbbb", "da', ""):
            for recorded, expected in ((True, "FAILED"), (False, "NOT YET")):
                with self.subTest(body=body, recorded=recorded), tempfile.TemporaryDirectory() as td:
                    rig = rigmod.Rig("offline.invalid", td)
                    old = dict(capture="a" * 32, model=pi4, hardware="h" * 64, date="2026-12-04 08:00",
                               commit="aaaaaaa")
                    rig.save_json("12/sliced-link/" + "a" * 32, "final", old, run=old)
                    stub = dict(commit="bbbbbbb", date="2026-12-05 08:00", capture="b" * 32, mode="sliced")
                    if recorded:
                        stub["engine_broken"] = list(broken)
                    live = rig.save_json("12/sliced-link/" + "b" * 32, "final", stub, run={
                        k: stub.get(k) for k in ("commit", "date", "capture", "hardware", "model", "engine_broken")})
                    # the cut-short write, in the stub's place (the saved one kept aside, as a rerun keeps it)
                    cut = new_evidence(Path(live))
                    cut.write_text(body, encoding="utf-8")
                    real = s.evaluate
                    with patch.object(s, "evaluate", side_effect=lambda f, data, run: (
                            ("PASSED", "observed", []) if data.get("capture") == "a" * 32 else real(f, data, run))):
                        rig.engine_broken = tuple(broken) if recorded else None
                        s.judgment(rig, live)
                        for replay in (False, True):
                            if replay:
                                rejudge.rejudge(rigmod.Rig("offline.invalid", td), only=["12.2"])
                            entry = rig.read_json("verdicts.json", {})["12.2"]
                            self.assertEqual((entry["verdict"], entry["commit"]), (expected, "bbbbbbb"),
                                             entry["what"])
                            self.assertIn("unreadable sliced capture", entry["what"])
                            if recorded:
                                self.assertEqual(entry.get("engine_broken"), broken)
                                self.assertIn("Crone.engine is nil", entry["what"])

    def test_a_live_run_records_its_broken_engine_in_final_json_and_12_2_fails_on_it(self):
        # #2035: the record `run` writes is the only way a live run's broken engine reaches 12.2 (#1806)
        import rejudge
        import rig as rigmod
        import sliced_link as s
        import sliced_link_fixture
        from unittest.mock import MagicMock, patch

        broken = ["sclang", "Crone.engine is nil"]
        record = self.joined_capture()
        record.update(date="2026-12-05 08:00", source=dict(name="source.wav", sha256=s.SOURCE_SHA256), takes=[])
        fixture = MagicMock()
        fixture.__enter__.return_value = fixture

        def make_fixture(rig, ident, **_):
            fixture.restoration = dict(record["fixture_restoration"], capture_id=ident)
            return fixture

        def clock(rig, mode, *, run_id, capture, clock_owner, observe):
            # a capture that reads PASSED but for its broken engine: qualified, restored, its arms clean
            data = dict(record, capture=run_id, fixture_restoration=dict(fixture.restoration))
            rig.save_json("12/sliced-link/" + run_id, "capture", data,
                          run={k: data[k] for k in ("commit", "date", "capture", "hardware", "model")})

        with tempfile.TemporaryDirectory() as td:
            rig = rigmod.Rig("offline.invalid", td)
            rig.engine_broken = tuple(broken)
            with (patch("link_clock.link_binary"), patch.object(sliced_link_fixture, "recover"),
                  patch.object(sliced_link_fixture, "Fixture", side_effect=make_fixture),
                  patch.object(s, "verified_path"), patch.object(s, "measure_takes", return_value=[]),
                  patch.object(s, "combine_arms", return_value=("PASSED", "four clean arms"))):
                self.assertEqual(s.run(rig, clock), 0)
                final, = Path(td).glob("12/sliced-link/*/final.json")
                saved = rig.read_json(final.relative_to(td).as_posix(), {})
                self.assertEqual(saved.get("engine_broken"), broken)
                for replay in (False, True):
                    if replay:
                        rejudge.rejudge(rigmod.Rig("offline.invalid", td), only=["12.2"])
                    entry = rig.read_json("verdicts.json", {})["12.2"]
                    self.assertEqual(entry["verdict"], "FAILED", (replay, entry["what"]))
                    self.assertIn("Crone.engine is nil", entry["what"])
                    self.assertIn(final.parent.name, entry["evidence"])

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

    def test_a_final_with_no_run_record_never_lets_an_older_pass_stand(self):
        # #2031 follow-up: a final.json whose entry runs.json lacks cannot be dated or identified, so it cannot be
        # shown older than the Pi 4 capture: 12.2 reads NOT YET naming it, live and on a rejudge
        import json
        import os
        import time
        import rejudge
        import rig as rigmod
        import sliced_link as s
        from unittest.mock import patch

        pi4 = "Raspberry Pi 4 Model B Rev 1.5"
        stub = dict(commit="bbbbbbb", date="2026-12-05 08:00", capture="b" * 32, mode="sliced",
                    engine_broken=["sclang", "Crone.engine is nil"])
        for body in (json.dumps(stub), json.dumps(dict(stub, date="2026-12-01 08:00")), '{"commit": "bb', ""):
            with self.subTest(body=body), tempfile.TemporaryDirectory() as td:
                rig = rigmod.Rig("offline.invalid", td)
                old = dict(capture="a" * 32, model=pi4, hardware="h" * 64, date="2026-12-04 08:00", commit="aaaaaaa")
                rig.save_json("12/sliced-link/" + "a" * 32, "final", old, run=old)
                orphan = new_evidence(Path(td, "12/sliced-link", "b" * 32, "final.json"))
                orphan.parent.mkdir()
                orphan.write_text(body, encoding="utf-8")
                written = time.mktime(time.strptime("2026-12-06 08:00", "%Y-%m-%d %H:%M"))  # after the PASSED's run
                os.utime(orphan, (written, written))
                with patch.object(s, "evaluate", side_effect=lambda f, data, run: (
                        ("PASSED", "observed", []) if data.get("model") == pi4 else ("NOT YET", "no capture", []))):
                    s.judgment(rig, str(orphan))
                    for replay in (False, True):
                        if replay:
                            rejudge.rejudge(rigmod.Rig("offline.invalid", td), only=["12.2"])
                        entry = rig.read_json("verdicts.json", {})["12.2"]
                        self.assertEqual(entry["verdict"], "NOT YET", entry["what"])
                        self.assertIn("12/sliced-link/%s/final.json" % ("b" * 32), entry["what"])
                        self.assertIn("no entry in runs.json", entry["what"])
                        # round 2: a remedy that clears it, and nothing saying the chosen capture is the older one
                        self.assertIn("restore its entry in runs.json", entry["what"])
                        self.assertIn("move it out of 12/sliced-link/", entry["what"])
                        self.assertNotIn("an older capture", entry["what"])

    def test_an_unrecorded_final_blocks_12_2_only_while_it_is_not_shown_older(self):
        # #2031, round 2: an unrecorded final.json is dated by its own `date` and its file's time, each as a run's
        # date is written; it lets the chosen capture stand only when every date it has is before that capture's
        # run (the same minute is not before). One newer, or with no date at all, blocks with a remedy that works
        import json
        import os
        import time
        import rejudge
        import rig as rigmod
        import sliced_link as s
        from unittest.mock import patch

        pi4 = "Raspberry Pi 4 Model B Rev 1.5"
        chosen_date = "2026-12-09 08:00"

        def stamp(text):
            return time.mktime(time.strptime(text, "%Y-%m-%d %H:%M"))
        orphan_row = dict(commit="old", capture="b" * 32, mode="sliced")
        cases = (
            # (case, body, file time, PASSED stands)
            ("the reviewer's: older by both", json.dumps(dict(orphan_row, date="2026-11-01 08:00")),
             "2026-11-01 08:00", True),
            ("older by its date, written after", json.dumps(dict(orphan_row, date="2026-11-01 08:00")),
             "2026-12-10 09:00", False),
            ("newer by its date", json.dumps(dict(orphan_row, date="2026-12-10 09:00")), "2026-11-01 08:00", False),
            ("the same minute", json.dumps(dict(orphan_row, date=chosen_date)), chosen_date, False),
            ("no date of its own, written before", '{"commit": "ol', "2026-11-01 08:00", True),
            ("no date of its own, written after", "", "2026-12-10 09:00", False),
            ("a malformed date, written before", json.dumps(dict(orphan_row, date="yesterday")), "2026-11-01 08:00",
             True),
            ("nothing dates it", "", None, False),
        )
        for case, body, written, stands in cases:
            with self.subTest(case=case), tempfile.TemporaryDirectory() as td:
                rig = rigmod.Rig("offline.invalid", td)
                orphan = new_evidence(Path(td, "12/sliced-link", "b" * 32, "final.json"))
                orphan.parent.mkdir(parents=True)
                orphan.write_text(body, encoding="utf-8")
                if written:
                    os.utime(orphan, (stamp(written), stamp(written)))
                new = dict(capture="c" * 32, model=pi4, hardware="h" * 64, date=chosen_date, commit="ccccccc")
                path = rig.save_json("12/sliced-link/" + "c" * 32, "final", new, run=new)
                real = s.file_time

                def file_time(name):
                    if written is None and Path(name) == orphan:
                        return None  # its time unreadable
                    return real(name)
                with patch.object(s, "evaluate", side_effect=lambda f, data, run: (
                        ("PASSED", "observed", []) if data.get("model") == pi4 else ("NOT YET", "no capture", []))), \
                        patch.object(s, "file_time", side_effect=file_time):
                    s.judgment(rig, str(path))
                    for replay in (False, True):
                        if replay:
                            rejudge.rejudge(rigmod.Rig("offline.invalid", td), only=["12.2"])
                        entry = rig.read_json("verdicts.json", {})["12.2"]
                        self.assertIn("12/sliced-link/%s/final.json" % ("b" * 32), entry["what"])
                        if stands:
                            self.assertEqual(entry["verdict"], "PASSED", entry["what"])
                            self.assertIn("older than the chosen capture", entry["what"])
                            # judged from the chosen capture alone: its run's commit and date, not the file's
                            self.assertEqual((entry["evidence"], entry["commit"], entry["dated_by"]),
                                             ("12/sliced-link/%s/final.json" % ("c" * 32), "ccccccc", "run"))
                        else:
                            self.assertEqual(entry["verdict"], "NOT YET", entry["what"])
                            self.assertIn("restore its entry in runs.json", entry["what"])
                            self.assertIn("move it out of 12/sliced-link/", entry["what"])
                            self.assertIn("rig.sh rejudge 12.2", entry["what"])
                            self.assertNotIn("an older capture", entry["what"])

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
        with (patch.object(s, "verified_path"), patch.object(s, "qualified_setup", return_value=True),
              patch.object(s, "cleanup_problems", return_value=[]),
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
                failed = [arm for arm in arms if arm["verdict"] == "FAILED"]
                self.assertEqual([arm["id"] for arm in failed], [good["id"]])
                self.assertIn(good["id"], why)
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

    def test_run_cleanup_withholds_a_pass_but_keeps_a_qualified_prior_fault(self):
        from unittest.mock import patch
        import sliced_link as s

        record = self.joined_capture()
        record.update(date="2026-12-04 05:00", source=dict(name="source.wav", sha256=s.SOURCE_SHA256),
                      takes=[])
        folder = Path(record["capture"])
        def replay(data, outcome, why):
            with (patch.object(s, "verified_path"), patch.object(s, "measure_takes", return_value=[]),
                  patch.object(s, "combine_arms", return_value=(outcome, why))):
                return s.evaluate(folder, data, record)[:2]

        for data, reasons in (
            (dict(record, left=None, error="KeyboardInterrupt"), ("disconnect", "KeyboardInterrupt")),
            (dict(record, restored=False, final_clock_params={}), ("clock",)),
            (dict(record, fixture_restoration=dict(record["fixture_restoration"], files=False,
                                                   verified=False)), ("files",)),
            (dict(record, error="last action failed"), ("last action failed",)),
            (dict(record, cleanup_errors=1), ("cleanup",)),
        ):
            with self.subTest(reasons=reasons):
                status, text = replay(data, "FAILED", "stretch 90 step 32 missing")
                self.assertEqual(status, "FAILED")
                self.assertIn("step 32", text)
                for reason in reasons:
                    self.assertIn(reason, text)
                self.assertEqual(replay(data, "PASSED", "four clean arms")[0], "NOT YET")
        self.assertEqual(replay(record, "PASSED", "four clean arms")[0], "PASSED")
        for data in (dict(record, initial=dict(record["initial"], source="link")),
                     dict(record, device_to_peer=None), dict(record, hardware="foreign"),
                     dict(record, fixture_restoration=dict(record["fixture_restoration"], capture_id="d"*32))):
            self.assertEqual(replay(data, "FAILED", "unattributed")[0], "NOT YET")

    def test_sliced_acquisition_keeps_the_first_interrupt_and_both_cleanup_errors(self):
        import rig as rigmod
        import sliced_link as s
        import sliced_link_fixture
        from unittest.mock import MagicMock, patch

        primary = KeyboardInterrupt("second arm interrupted")
        peer = MagicMock()
        peer.key.side_effect = [None, TimeoutError("peer stop timed out")]
        fixture = MagicMock()
        fixture.__enter__.return_value = fixture
        fixture.load.return_value = {}
        fixture.__exit__.side_effect = RuntimeError("fixture files unresolved")
        fixture.restoration = {"verified": False}
        def clock(rig, mode, *, run_id, capture, clock_owner, observe):
            folder = "12/sliced-link/" + run_id
            data = dict(rig.this_run(), capture=run_id, mode=mode)
            try:
                capture(peer, data, folder, data.copy())
            finally:
                rig.save_json(folder, "capture", data, run=rig.this_run())
        with tempfile.TemporaryDirectory() as td:
            rig = rigmod.Rig("offline.invalid", td)
            with (patch("link_clock.link_binary"), patch.object(sliced_link_fixture, "recover"),
                  patch.object(sliced_link_fixture, "Fixture", return_value=fixture),
                  patch.object(s, "capture_arm", side_effect=[None, primary])):
                with self.assertRaises(KeyboardInterrupt) as raised:
                    s.run(rig, clock)
            self.assertIs(raised.exception, primary)
            final, = Path(td).glob("12/sliced-link/*/final.json")
            data = rig.read_json(str(final.relative_to(td)), {})
            self.assertEqual(data["error"], "second arm interrupted")
            self.assertIn("peer stop timed out", str(data["cleanup_errors"]))
            self.assertIn("fixture files unresolved", str(data["cleanup_errors"]))

    def test_interrupted_arm_reports_its_own_failed_stop(self):
        from unittest.mock import MagicMock, patch
        import sliced_link as s

        fixture, peer = MagicMock(), MagicMock()
        interrupt = KeyboardInterrupt("interrupted during preparation")
        fixture.prepare.side_effect = interrupt
        fixture.stop.side_effect = TimeoutError("arm stop timed out")
        take = dict(id="b"*32, mode="stretch", bpm=90)
        with patch("link_clock.device_tempo"), patch("link_clock.await_device"):
            with self.assertRaises(KeyboardInterrupt) as caught:
                s.capture_arm(None, peer, fixture, take, "", {}, lambda phase: None, None)
        self.assertIs(caught.exception, interrupt)
        self.assertEqual(take["error"], "interrupted during preparation")
        self.assertEqual(take["stop_error"], "arm stop timed out")

    def test_timing_finish_cannot_mask_an_arm_interruption(self):
        from unittest.mock import MagicMock, patch
        import sliced_link as s

        fixture, peer, pair = MagicMock(), MagicMock(), MagicMock()
        interrupt = KeyboardInterrupt("interrupted while observing peer")
        peer.monitor.side_effect = interrupt
        pair.__enter__.return_value = pair
        pair.finish.side_effect = TimeoutError("clock snapshot timed out")
        take = dict(id="b"*32, mode="stretch", bpm=90)
        with (patch("link_clock.device_tempo"), patch("link_clock.await_device"),
              patch("sliced_link_time.TimingPair", return_value=pair)):
            with self.assertRaises(KeyboardInterrupt) as caught:
                s.capture_arm(None, peer, fixture, take, "", {}, lambda phase: None, None)
        self.assertIs(caught.exception, interrupt)
        self.assertEqual(take["error"], "interrupted while observing peer")
        self.assertIn("clock snapshot timed out", str(take["cleanup_errors"]))

    def test_initial_clock_interrupt_remains_primary_when_clock_restore_and_peer_close_fail(self):
        from contextlib import ExitStack
        from unittest.mock import MagicMock, patch
        import link_clock
        import rig as rigmod

        original = KeyboardInterrupt("initial clock interrupted")
        record = self.joined_capture()
        with tempfile.TemporaryDirectory() as td, ExitStack() as mocks:
            rig = rigmod.Rig("offline.invalid", td)
            def stub(name, **kwargs):
                return mocks.enter_context(patch(name, **kwargs))
            peer = stub("link_peer.Peer").return_value
            peer.wait.return_value = record["alone"]
            peer.close.side_effect = OSError("close timed out")
            owner = stub("sliced_clock_owner.ClockOwner").return_value
            owner.change.side_effect = original
            stub("sliced_clock_owner.recover", side_effect=TimeoutError("clock restore timed out"))
            stub("sliced_link_fixture.recover")
            fixture = stub("sliced_link_fixture.Fixture").return_value
            fixture.restoration = {"verified": False}
            stub("link_clock.link_binary", return_value=__file__)
            stub("link_clock.read", return_value=record["initial"])
            stub("link_clock.late.saved_params", return_value=record["original_clock_params"])
            stub("link_clock.time.sleep")
            stub("link_clock.subprocess.check_output", side_effect=["", "LinkHut:out_1"])
            stub("section7.board_model", return_value=record["model"])
            rig.device = MagicMock()
            rig.device.lua_value.return_value = "true"
            rig.device.ssh.return_value = "11223344"
            with self.assertRaises(KeyboardInterrupt) as raised:
                link_clock.link_clock(rig, "sliced")
            self.assertIs(raised.exception, original)
            final, = Path(td).glob("12/sliced-link/*/final.json")
            data = rig.read_json(final.relative_to(td), {})
            self.assertEqual(data["error"], "initial clock interrupted")
            self.assertTrue(any("clock restore timed out" in e for e in data["cleanup_errors"]))
            self.assertTrue(any("close timed out" in e for e in data["cleanup_errors"]))
            verdict = rig.read_json("verdicts.json", {})["12.2"]
            self.assertEqual(verdict["verdict"], "NOT YET")
            self.assertIn("initial clock interrupted", verdict["what"])

    def test_peer_boundary_tempos_must_be_finite_and_match_before_scoring_audio(self):
        from unittest.mock import patch
        import sliced_link as s

        record = self.joined_capture()
        folder = Path(record["capture"])
        path = "/capture/sliced-link-" + folder.name + ".wav"
        source = dict(sha256=s.SOURCE_SHA256)
        loaded = dict(source, frames=96000, path=path)
        ident = "d" * 32
        device = dict(record["device_to_peer"]["device"], bpm=90)
        peer = dict(record["device_to_peer"]["peer"], bpm=90, playing=True)
        take = dict(mode="stretch", bpm=90, id=ident, before=dict(source, capture_id=folder.name, path=path),
                    timing=dict(capture_id=ident), recorder_errors=[], peer_before=peer, peer_after=peer,
                    device_clock_before=device, device_clock_after=device, peer_monitor={}, recorded_interval=[])
        for endpoint in ("peer_before", "peer_after"):
            for bpm in (90.009, 90.02, float("nan"), float("inf"), float("-inf")):
                with self.subTest(endpoint=endpoint, bpm=bpm), patch.object(s, "peer_coverage", return_value=False) as monitor:
                    arm = s.measure_arm(folder, dict(take, **{endpoint: dict(peer, bpm=bpm)}), source, loaded)
                    if bpm == 90.009:
                        monitor.assert_called_once()
                    else:
                        monitor.assert_not_called()
                        self.assertEqual(arm["detail"], "unqualified LinkHut clock")

    def test_a_nonfinite_detached_peer_cannot_establish_the_tempo_challenge(self):
        import sliced_link as s

        record = self.joined_capture()
        self.assertTrue(s.qualified_setup(record))
        for bpm in (float("-inf"), float("inf"), float("nan"), True, "120", None):
            detached = record["detached"]
            peer = dict(detached["peer"], bpm=bpm)
            self.assertFalse(s.qualified_setup(dict(record, detached=dict(detached, peer=peer))))
