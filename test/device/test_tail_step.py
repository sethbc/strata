"""Section 16.2's 10 ms step belongs to one output of one marked decay."""
import unittest

import judge
import section16


class TailStep(unittest.TestCase):
    def setUp(self):
        from tests import Section16
        self.case = Section16()
        self.references = [{"placement": "after stop"}] * 2

    def test_one_arm_can_disprove_the_limit_on_either_output(self):
        for side in ("left", "right"):
            for own, other, name in (("small_drop_db", "release_drop_db", "ordinary 0.3"),
                                     ("release_drop_db", "small_drop_db", "released")):
                for drop, expected in ((9.99, judge.NOT_YET), (10.0, judge.FAILED), (16.19, judge.FAILED)):
                    with self.subTest(side=side, arm=name, drop=drop):
                        out = self.case.moves()
                        size = (out if side == "left" else out["right_channel"])["size"]
                        size[own], size[other] = drop, None
                        verdict, detail = judge.reverb_moves(out, self.references)
                        self.assertEqual(verdict, expected, detail)
                        left, right = detail.split("; right: ")
                        own_side, other_side = (left, right) if side == "left" else (right, left)
                        self.assertNotIn("an abrupt step", other_side)
                        if expected == judge.FAILED:
                            self.assertIn(name + " tail had an abrupt step", own_side)
                            self.assertIn("%.2f dB" % drop, own_side)

    def test_step_needs_its_own_placement_and_a_finite_reading(self):
        for kind, own, other, after in (("size", "release_drop_db", "small_drop_db", "released_after"),
                                        ("small_reference", "small_drop_db", "release_drop_db", "small_after")):
            for defect in ("missing marker", "wrong readback", "early fall", "late fall", "missing fall",
                           "NaN", "infinity", "string", "boolean"):
                with self.subTest(arm=kind, defect=defect):
                    out = self.case.moves()
                    clock = out["stage_clocks"]["size"] if kind == "size" else out["small_reference_state"]["clock"]
                    size = out["size"]
                    size[own], size[other] = 16.19, None
                    if defect == "missing marker":
                        clock["closing"][0] = None
                    elif defect == "wrong readback":
                        clock["events"][-1][1] = None
                    elif defect.endswith("fall"):
                        size[after]["fall_wav_s"] = {"early fall": 3, "late fall": 30, "missing fall": None}[defect]
                    else:
                        size[own] = {"NaN": float("nan"), "infinity": float("inf"), "string": "16.19",
                                     "boolean": True}[defect]
                    verdict, detail = judge.reverb_moves(out, self.references)
                    self.assertEqual(verdict, judge.NOT_YET, detail)
                    self.assertNotIn("an abrupt step", detail)

    def test_only_ordinary_step_needs_ordinary_state_readbacks(self):
        out = self.case.moves()
        out["small_reference_state"]["after"]["size"] = .8
        out["size"].update(small_drop_db=16.19, release_drop_db=None)
        self.assertEqual(judge.reverb_moves(out, self.references)[0], judge.NOT_YET)
        out["size"].update(small_drop_db=None, release_drop_db=16.19)
        self.assertEqual(judge.reverb_moves(out, self.references)[0], judge.FAILED)

    def test_a_known_modern_case_never_uses_the_historical_paired_rule(self):
        for clue in ("other channel marker", "large_reference", "fdn_capture", "envelope trace"):
            with self.subTest(clue=clue):
                out = self.case.moves()
                for key in ("small_reference_state", "large_reference", "fdn_capture", "matched_fdn", "live_captures"):
                    out.pop(key, None)
                for row in (out, out["right_channel"]):
                    for key in ("released_after", "small_after"):
                        row["size"][key].pop("fall_wav_s", None)
                out["size"]["release_drop_db"] = 16.19
                out["stage_clocks"]["size"]["events"][-1][1] = None
                if clue == "other channel marker":
                    out["right_channel"]["size"]["small_after"]["fall_wav_s"] = 6.6
                elif clue == "envelope trace":
                    out["size"]["small_after"]["trace"] = {}
                else:
                    out[clue] = {}
                verdict, detail = judge.reverb_moves(out, self.references)
                self.assertEqual(verdict, judge.NOT_YET, detail)
                self.assertNotIn("an abrupt step", detail)

    def test_a_malformed_sibling_size_has_no_placed_tail(self):
        out = self.case.moves()
        out["size"] = "partial"
        self.assertEqual(section16.size_tail_placements(out), (False, False))

    def test_historical_unmarked_pair_can_prove_only_its_original_observations(self):
        out = self.case.moves()
        self.assertEqual(judge.reverb_moves(out, self.references)[0], judge.PASSED)
        for key in ("small_reference_state", "fdn_capture", "matched_fdn", "live_captures", "right_channel"):
            del out[key]
        for key in ("released_after", "small_after"):
            del out["size"][key]["fall_wav_s"]
        self.assertEqual(judge.reverb_moves(out, self.references)[0], judge.NOT_YET)
        out["size"]["small_drop_db"] = 10.0
        self.assertEqual(judge.reverb_moves(out, self.references)[0], judge.FAILED)
        out["size"]["release_drop_db"] = None
        self.assertEqual(judge.reverb_moves(out, self.references)[0], judge.NOT_YET)
        out["size"]["clicks"] = 1
        self.assertEqual(judge.reverb_moves(out, self.references)[0], judge.FAILED)
