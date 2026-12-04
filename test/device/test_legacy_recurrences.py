"""Pre-ID recurrence evidence across folder archives and name reuse."""
import os
from pathlib import Path
import tempfile
import time
import unittest

from rig import Rig, relocate_recurrences


class LegacyRecurrences(unittest.TestCase):
    member = "4/capture.v1/take/metrics.json"

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.rig = Rig("offline.invalid", temp.name, results_path=str(self.root / "R.md"))

    def record_legacy(self):
        self.rig.write_json_atomic("recurrences.json", {
            "#1391": [{"what": "10 lost", "at": "2026-11-28 18:00:00", "evidence": self.member}]})

    def replay(self):
        entries, _ = relocate_recurrences(self.rig.out, self.rig.read_json("recurrences.json", {}))
        return entries["#1391"][0]

    def test_observed_member_follows_its_moved_parent(self):
        self.rig.save_json("4/capture.v1/take", "metrics", {"loss": 10},
                           run={"date": "2026-11-28 17:00", "commit": "original"})
        self.record_legacy()
        self.rig.evidence_path("4", "capture.v1")
        self.rig.save_json("4/capture.v1/take", "metrics", {"loss": 0})
        self.assertEqual(self.rig.read_json(self.replay()["evidence"], None), {"loss": 10})
        self.assertEqual(self.rig.read_json(self.member, None), {"loss": 0})

    def test_preexisting_archives_with_competing_members_are_unresolved(self):
        for loss in (10, 3):
            self.rig.save_json("4/capture.v1/take", "metrics", {"loss": loss})
            self.rig.evidence_path("4", "capture.v1")
        self.rig.save_json("4/capture.v1/take", "metrics", {"loss": 0})
        self.record_legacy()
        row = self.replay()
        self.assertEqual(row["evidence"], "")
        self.assertEqual(row["unresolved_evidence"], [self.member])

    def test_missing_member_stays_unresolved_when_its_path_is_reused(self):
        self.rig.save_json("4/capture.v1/take", "metrics", {"loss": 10})
        self.record_legacy()
        (self.root / self.member).unlink()
        self.rig.evidence_path("4", "capture.v1")
        self.rig.save_json("4/capture.v1/take", "metrics", {"loss": 0})
        row = self.replay()
        self.assertEqual(row["evidence"], "")
        self.assertEqual(row["unresolved_evidence"], [self.member])

    def test_missing_file_stays_unresolved_on_direct_reuse(self):
        self.rig.save_json("4/capture.v1/take", "metrics", {"loss": 10})
        self.record_legacy()
        (self.root / self.member).unlink()
        self.rig.save_json("4/capture.v1/take", "metrics", {"loss": 0})
        row = self.replay()
        self.assertEqual(row["evidence"], "")
        self.assertEqual(row["unresolved_evidence"], [self.member])

    def test_prior_load_trial_cannot_bind_to_a_new_write_after_pruning(self):
        for keep_earlier in (False, True):
            name = "load-gaps-high-" + ("60s" if keep_earlier else "16s")
            path = "1388/" + name + ".json"
            with self.subTest(keep_earlier=keep_earlier):
                if keep_earlier:
                    earlier = self.rig.save_json("1388", name, {"xruns": 1})
                    os.utime(earlier, (10000, 10000))
                source = self.rig.save_json("1388", name, {"xruns": 10})
                self.rig.write_json_atomic("recurrences.json", {
                    "#1388": [{"at": "2026-11-28 18:00:00", "what": "10 xruns", "evidence": path}]})
                Path(source).unlink()
                self.rig.save_json("1388", name, {"xruns": 0})
                row = self.rig.read_json("recurrences.json", {})["#1388"][0]
                self.assertEqual(row["evidence"], "")
                self.assertEqual(row["unresolved_evidence"], [path])

    def test_offline_later_capture_alone_cannot_explain_previous_loss(self):
        self.rig.save_json("4/capture.v1/take", "metrics", {"loss": 0},
                           run={"date": "2026-12-02 09:00", "commit": "replacement"})
        self.record_legacy()
        row = self.replay()
        self.assertEqual(row["evidence"], "")
        self.assertEqual(row["unresolved_evidence"], [self.member])

    def test_moving_a_later_capture_preserves_its_excluding_date(self):
        self.rig.save_json("4/capture.v1/take", "metrics", {"loss": 0},
                           run={"date": "2026-12-02 09:00", "commit": "replacement"})
        self.record_legacy()
        self.rig.evidence_path("4", "capture.v1")
        row = self.replay()
        self.assertEqual(row["evidence"], "")
        self.assertEqual(row["unresolved_evidence"], [self.member])

    def test_old_archive_with_date_indexed_under_original_folder_is_still_later(self):
        self.rig.save_json("4/capture.v1/take", "metrics", {"loss": 0},
                           run={"date": "2026-12-02 09:00", "commit": "replacement"})
        # Earlier rigs moved the folder but left its member's run at the old path.
        (self.root / "4/capture.v1").rename(self.root / "4/capture.v1-20261202-090000")
        self.record_legacy()
        row = self.replay()
        self.assertEqual(row["evidence"], "")
        self.assertEqual(row["unresolved_evidence"], [self.member])

    def test_settled_load_trial_whose_archive_was_pruned_is_unresolved(self):
        name = "load-gaps-high-60s"
        source = self.rig.save_json("1388", name, {"xruns": 10})
        closed = time.mktime(time.strptime("2026-11-28 18:03:00", "%Y-%m-%d %H:%M:%S"))
        os.utime(source, (closed, closed))
        self.rig.write_json_atomic("recurrences.json", {"#1388": [{
            "at": "2026-11-28 18:00:00", "what": "10 xruns", "evidence": "1388/" + name + ".json"}]})
        self.rig.save_json("1388", name, {"xruns": 0})
        saved = self.rig.read_json("recurrences.json", {})
        archive = saved["#1388"][0]["evidence"]
        self.assertEqual(self.rig.read_json(archive, None), {"xruns": 10})
        (self.root / archive).unlink()
        replayed, _ = relocate_recurrences(self.rig.out, saved)
        row = replayed["#1388"][0]
        self.assertEqual(row["evidence"], "")
        self.assertEqual(row["unresolved_evidence"], [archive])
