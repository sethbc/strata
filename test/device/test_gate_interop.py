"""The gate's live selection and offline replay over archived measurements."""
import tempfile
import unittest
from unittest.mock import patch

import judge
import rejudge
import rig
import section1391
from test_rig_safety import inside_window


class GateInterop(unittest.TestCase):
    old = {"commit": "aaaacccc", "date": "2026-12-02 10:00"}
    new = {"commit": "bbbbdddd", "date": "2026-12-03 10:00"}
    probe = ("voice 5 missing mix", "1391/probe-broken.txt")

    def setUp(self):
        from tests import Gate1391
        inside_window(self)
        self.trials = Gate1391()
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.rig = rig.Rig("offline.invalid", folder.name)
        self.rig.device = None

    def save(self, name, data, run):
        self.rig.save_json("1391", name, data, run=run)

    def complete(self, run):
        self.save("count-proof", self.trials.proof(), run)
        self.save("gated", self.trials.gated(), run)
        self.save("unpaced", self.trials.unpaced(), run)

    def results(self):
        section1391.judgment(self.rig)
        yield self.rig.read_json("verdicts.json", {})["#1391"]
        replay = rig.Rig("offline.invalid", self.rig.out)
        replay.device = None
        self.assertEqual(rejudge.rejudge(replay, only=["#1391"]), ["#1391"])
        yield replay.read_json("verdicts.json", {})["#1391"]

    def test_a_broken_preflight_cannot_fail_a_previous_commits_measurements(self):
        self.complete(self.old)
        self.save("count-proof", self.trials.proof(), self.new)
        self.rig.engine_broken = self.probe
        for row in self.results():
            self.assertEqual((row["commit"], row["verdict"]), (self.old["commit"], judge.PASSED))
            self.assertNotIn("engine_broken", row)

    def test_measured_graph_follows_its_gated_capture_until_replaced(self):
        self.complete(self.old)
        self.rig.engine_broken = self.probe
        # Drive the gated step through its normal save and verdict. Only the device I/O is supplied.
        with patch.object(self.rig, "listen"), patch.object(self.rig, "quiet"), \
                patch.object(self.rig, "this_run", return_value=self.old), \
                patch.object(section1391, "with_counting", return_value=self.trials.gated()):
            section1391.gated(self.rig)
        self.rig.engine_broken = None
        for row in self.results():
            self.assertEqual((row["verdict"], row.get("engine_broken")), (judge.FAILED, list(self.probe)))
            self.assertEqual(row["probe_ids"], [row["evidence_ids"]["1391/gated.json"]])
        self.save("unpaced", self.trials.unpaced(), self.old)
        for row in self.results():
            self.assertEqual(row["verdict"], judge.FAILED)
        self.save("gated", self.trials.gated(), self.old)
        for row in self.results():
            self.assertEqual(row["verdict"], judge.PASSED)
            self.assertNotIn("engine_broken", row)

    def test_replay_keeps_an_existing_graph_verdict_on_its_original_ids(self):
        self.complete(self.old)
        self.rig.engine_broken = self.probe
        self.rig.verdict("#1391", judge.PASSED, "saved gate reading",
                         "1391/count-proof.json, 1391/gated.json, 1391/unpaced.json")
        self.rig.engine_broken = None
        # The same files now have one archived name.
        self.save("count-proof", self.trials.proof(), self.new)
        for row in self.results():
            self.assertEqual((row["verdict"], row.get("engine_broken")), (judge.FAILED, list(self.probe)))
            self.assertEqual(set(row["probe_ids"]), set(row["evidence_ids"].values()))
        self.complete(self.new)
        for row in self.results():
            self.assertEqual(row["verdict"], judge.PASSED)
            self.assertNotIn("engine_broken", row)

    def test_legacy_graph_with_a_told_reading_replays_on_its_recorded_inputs(self):
        self.complete(self.old)
        self.save("lateness", {"text": "legacy recall phase"}, self.old)
        ledger = self.rig.read_json("runs.json", {})
        self.rig.write_json_atomic("runs.json", {path: self.old for path in ledger})
        self.rig.engine_broken = self.probe
        core = ["1391/count-proof.json", "1391/gated.json", "1391/unpaced.json"]
        self.rig.verdict("#1391", judge.PASSED, "historical gate reading",
                         ", ".join(core + ["1391/lateness.json"]), judged_from=core)
        self.rig.engine_broken = None
        for row in self.results():
            self.assertEqual((row["verdict"], row.get("engine_broken")), (judge.FAILED, list(self.probe)))
            self.assertNotIn("probe_ids", row)

    def test_partial_loss_supersedes_old_pass_only_with_its_own_count_proof(self):
        self.complete(self.old)
        self.save("lateness", {"text": "old arrival"}, self.old)
        measured = self.trials.gated(**{"set load (cuts)": {"lost": 2}})
        measured["events"] = measured["events"][:1]
        self.save("gated", measured, self.new)
        for row in self.results():
            self.assertEqual((row["commit"], row["verdict"]), (self.old["commit"], judge.PASSED))
        self.save("count-proof", self.trials.proof(), self.new)
        self.save("lateness", {"text": "new arrival"}, self.new)
        for row in self.results():
            self.assertEqual((row["commit"], row["verdict"]), (self.new["commit"], judge.FAILED))
            self.assertIn("2 commands lost", row["what"])
            self.assertIn("new arrival", row["what"])
            self.assertNotIn("old arrival", row["what"])
            self.assertNotIn("unpaced.json", row["evidence"])
        self.save("gated", self.trials.gated(), self.new)
        for row in self.results():
            self.assertEqual((row["commit"], row["verdict"]), (self.old["commit"], judge.PASSED))

    def test_partial_gated_capture_reports_its_graph_and_its_actual_loss(self):
        self.complete(self.old)
        self.save("count-proof", self.trials.proof(), self.new)
        measured = self.trials.gated(**{"set load (cuts)": {"lost": 2}})
        measured["events"] = measured["events"][:1]
        self.rig.engine_broken = self.probe
        with patch.object(self.rig, "listen"), patch.object(self.rig, "quiet"), \
                patch.object(self.rig, "this_run", return_value=self.new), \
                patch.object(section1391, "with_counting", return_value=measured):
            section1391.gated(self.rig, "set load (cuts)")
        self.rig.engine_broken = None
        for row in self.results():
            self.assertEqual((row["commit"], row["verdict"]), (self.new["commit"], judge.FAILED))
            self.assertEqual(row.get("engine_broken"), list(self.probe))
            self.assertIn("2 commands lost", row["what"])
            self.assertNotIn("unpaced.json", row["evidence"])

    def test_unread_unpaced_refill_retains_a_loss_only_at_verified_paced_settings(self):
        self.complete(self.old)
        self.save("count-proof", self.trials.proof(), self.new)
        paced = self.trials.gated(**{"set load (cuts)": {"lost": 2}})
        self.save("gated", paced, self.new)
        control = self.trials.unpaced(lost=4, repairs=0)
        del control["settings"]["refill"]
        self.save("unpaced", control, self.new)
        for row in self.results():
            self.assertEqual((row["commit"], row["verdict"]), (self.new["commit"], judge.FAILED))
            self.assertIn("2 commands lost", row["what"])
            self.assertIn("unpaced run's gate settings missing refill", row["what"])
            self.assertNotIn("did not repair", row["what"])
            self.assertIn("with the window opened not measured", row["what"])
        for refill in (None, 1):
            with self.subTest(refill=refill):
                paced["settings"]["refill"] = refill
                self.save("gated", paced, self.new)
                for row in self.results():
                    self.assertEqual((row["commit"], row["verdict"]), (self.old["commit"], judge.PASSED))

    def historical_graph(self, legacy=False):
        self.complete(self.old)
        if legacy:
            ledger = self.rig.read_json("runs.json", {})
            self.rig.write_json_atomic("runs.json", {path: self.old for path in ledger})
        self.rig.engine_broken = self.probe
        self.rig.verdict("#1391", judge.PASSED, "historical gate reading",
                         "1391/count-proof.json, 1391/gated.json, 1391/unpaced.json")
        self.rig.engine_broken = None

    def test_a_historical_graph_returns_after_an_intervening_loss_on_another_commit(self):
        self.historical_graph()
        for row in self.results():
            self.assertEqual(row["verdict"], judge.FAILED)
        old_ids = set(row["evidence_ids"].values())
        self.save("count-proof", self.trials.proof(), self.new)
        self.save("gated", self.trials.gated(**{"set load (cuts)": {"lost": 2}}), self.new)
        for row in self.results():
            self.assertEqual((row["commit"], row["verdict"]), (self.new["commit"], judge.FAILED))
            self.assertIn("2 commands lost", row["what"])
            self.assertNotIn("engine_broken", row)
        self.save("gated", self.trials.gated(), self.new)
        for row in self.results():
            self.assertEqual((row["commit"], row["verdict"]), (self.old["commit"], judge.FAILED))
            self.assertEqual(row.get("engine_broken"), list(self.probe))
            self.assertEqual(set(row["probe_ids"]), old_ids)

    def test_pre_id_graph_follows_a_uniquely_recorded_archive(self):
        self.historical_graph(legacy=True)
        self.save("count-proof", self.trials.proof(), self.new)
        for row in self.results():
            self.assertEqual((row["commit"], row["verdict"]), (self.old["commit"], judge.FAILED))
            self.assertEqual(row.get("engine_broken"), list(self.probe))
            self.assertNotIn("probe_ids", row)
            self.assertRegex(row["evidence"], r"1391/count-proof-\d{8}-\d{6}")

    def test_pre_id_gate_date_is_the_latest_date_in_its_group(self):
        self.complete(self.old)
        ledger = self.rig.read_json("runs.json", {})
        for index, path in enumerate(sorted(ledger)):
            ledger[path] = dict(self.old, date="2026-12-02 10:0%d" % index)
        self.rig.write_json_atomic("runs.json", ledger)
        self.rig.engine_broken = self.probe
        self.rig.verdict("#1391", judge.PASSED, "historical gate reading", ", ".join(ledger))
        self.rig.engine_broken = None
        self.save("count-proof", self.trials.proof(), self.new)
        for row in self.results():
            self.assertEqual((row["commit"], row["verdict"]), (self.old["commit"], judge.FAILED))
            self.assertEqual(row.get("engine_broken"), list(self.probe))

    def test_pre_id_group_date_can_identify_its_only_later_member(self):
        self.complete(self.old)
        later = dict(self.old, date="2026-12-02 10:01")
        self.save("count-proof", self.trials.proof(), later)
        ledger = self.rig.read_json("runs.json", {})
        for run in ledger.values():
            del run["file_id"]
        self.rig.write_json_atomic("runs.json", ledger)
        self.rig.engine_broken = self.probe
        self.rig.verdict("#1391", judge.PASSED, "historical gate reading",
                         "1391/count-proof.json, 1391/gated.json, 1391/unpaced.json")
        self.rig.engine_broken = None
        self.save("count-proof", self.trials.proof(), self.new)
        for row in self.results():
            self.assertEqual((row["commit"], row["verdict"]), (self.old["commit"], judge.FAILED))
            self.assertEqual(row.get("engine_broken"), list(self.probe))

    def test_pre_id_graph_with_two_matching_archives_stays_unresolved(self):
        self.historical_graph(legacy=True)
        self.save("count-proof", self.trials.proof(), self.old)
        self.save("count-proof", self.trials.proof(), self.new)
        before = self.rig.read_json("verdicts.json", {})["#1391"]
        replay = rig.Rig("offline.invalid", self.rig.out)
        self.assertEqual(rejudge.rejudge(replay, only=["#1391"]), [])
        self.assertEqual(replay.read_json("verdicts.json", {})["#1391"], before)

    def test_ambiguous_old_graph_cannot_hide_a_new_independent_paced_loss(self):
        self.historical_graph(legacy=True)
        self.save("gated", self.trials.gated(**{"set load (cuts)": {"lost": 2}}), self.old)
        for row in self.results():
            self.assertEqual(row["verdict"], judge.FAILED)
            self.assertIn("2 commands lost", row["what"])
            self.assertNotIn("engine_broken", row)

    def test_a_partial_loss_cannot_use_a_proof_with_unknown_or_different_commit(self):
        for commit in (None, self.old["commit"]):
            with self.subTest(commit=commit):
                self.save("count-proof", self.trials.proof(), dict(self.old, commit=commit))
                self.save("gated", self.trials.gated(**{"set load (cuts)": {"lost": 2}}), self.new)
                for row in self.results():
                    self.assertEqual(row["verdict"], judge.NOT_YET, row["what"])
