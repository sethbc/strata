"""Two rig invocations sharing the same running Matron and stock Strata script."""
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest.mock import Mock, patch

import rig
import section16

ROOT = Path(__file__).resolve().parents[2]
DRIVER = """
arg[0]='test/run.lua'; package.path='test/?.lua;'..package.path
local h=require('helpers'); h.finish_startup(h.load_strata()); print=h.real_print
rig=dofile('test/device/driver.lua')
for line in io.lines() do
  local ok,err=pcall(assert(load(line)))
  if not ok then print('Lua error: '..tostring(err)) end
  print('end-of-response'); io.flush()
end
h.remove_tree(h.data_root)
"""


@unittest.skipUnless(shutil.which("lua"), "requires a Lua interpreter")
class ReverbSnapshot(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.session = subprocess.Popen(["lua", "-e", DRIVER], cwd=ROOT, stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, text=True)
        self.addCleanup(self.session.stdout.close)
        self.addCleanup(self.session.wait)
        self.addCleanup(self.session.stdin.close)
        wait = patch.object(section16.time, "sleep")
        wait.start()
        self.addCleanup(wait.stop)
        self.lua("params:set('reverb_mix',0.47)")

    def lua(self, code):
        self.session.stdin.write("assert(load(" + json.dumps(code) + "))()\n")
        self.session.stdin.flush()
        lines = []
        for line in self.session.stdout:
            if line.strip() == "end-of-response":
                return "".join(lines)
            lines.append(line)
        self.fail("Lua stopped before its reply")

    def runner(self, send, folder="first"):
        out = Path(self.tmp.name, folder)
        out.mkdir(exist_ok=True)
        runner = rig.Rig("offline", str(out), results_path=str(out / "RESULTS.md"))
        runner.listen, runner.quiet = Mock(), Mock(return_value=([], []))
        runner.device.lua = send
        runner.device.lua_value = Mock(side_effect=OSError("readback lost after setup"))
        return runner

    def send(self, code, **kwargs):
        return self.lua(code)

    def values(self):
        return self.lua("print(params:get('reverb_mix'));print(rig_kept4 and rig_kept4.reverb_mix or '-')").split()

    def test_missed_restore_and_lost_success_across_public_entries(self):
        for delivered in (False, True):
            with self.subTest(delivered=delivered):
                self.lua("params:set('reverb_mix',0.47)")
                original = KeyboardInterrupt("restore reply lost")
                def lose(code, **kwargs):
                    if kwargs["until"].startswith("rig-put"):
                        if delivered:
                            self.send(code, **kwargs)
                        raise original
                    return self.send(code, **kwargs)
                first = self.runner(lose)
                with self.assertRaises(KeyboardInterrupt) as caught:
                    section16.reverb_hold(first)
                self.assertIs(caught.exception, original)
                errors = first.read_json("16/reverb-hold.json", {})["acquisition_errors"]
                self.assertIn("readback lost after setup", errors)
                self.assertIn("restore: restore reply lost", errors)
                if delivered:
                    self.assertEqual(float(self.values()[0]), .47)
                    self.lua("params:set('reverb_mix',0.64)")
                else:
                    self.assertEqual(list(map(float, self.values())), [1, .47])
                    other = self.runner(self.send, "other")
                    section16.reverb_moves(other)
                    other.device.lua_value.assert_not_called()
                    self.assertEqual(list(map(float, self.values())), [1, .47])
                second = self.runner(self.send)
                section16.reverb_moves(second)
                second.device.lua_value.assert_called_once()
                current, saved = self.values()
                self.assertEqual((float(current), saved), (.64 if delivered else .47, "-"))

    def test_partial_put_preserves_edits_to_completed_drift_parameters_and_their_centers(self):
        self.lua("params:set('v1_buf_pos',0.22); params:set('v1_grain_pitch',1.2); "
                 "rig.state().drift_writing=true; params:set('v1_buf_pos',0.25); "
                 "params:set('v1_grain_pitch',1.3); rig.state().drift_writing=false")

        def values():
            fields = self.lua("print(params:get('v1_buf_pos'),rig.state().buf_pos_base[1],"
                              "params:get('v1_grain_pitch'),rig.state().grain_pitch_base[1])")
            return [float(value) for value in fields.split()]

        def interrupt_later_parameter(code, **kwargs):
            if not kwargs["until"].startswith("rig-put-"):
                return self.send(code, **kwargs)
            self.lua("saved_set=params.set; params.set=function(self,id,...) "
                     "if id=='v7_freq' then error('partial restore') end; return saved_set(self,id,...) end")
            try:
                response = self.send(code, **kwargs)
                self.assertIn("partial restore", response)
                return response
            finally:
                self.lua("params.set=saved_set")

        first = self.runner(interrupt_later_parameter)
        section16.reverb_hold(first)
        self.assertEqual(values(), [.25, .22, 1.3, 1.2])
        self.lua("params:set('v1_buf_pos',0.71); params:set('v1_grain_pitch',2.3)")
        second = self.runner(self.send)
        section16.reverb_moves(second)
        self.assertEqual(values(), [.71, .71, 2.3, 2.3])
        self.assertEqual(self.values()[-1], "-")

    def test_interrupted_retry_handoff_keeps_the_first_interrupt_and_the_live_owner(self):
        original, later = KeyboardInterrupt("put interrupted"), SystemExit(129)
        def lose(code, **kwargs):
            marker = kwargs["until"]
            if marker.startswith("rig-put-"):
                raise original
            if marker.startswith("rig: reverb-retry-"):
                raise later
            return self.send(code, **kwargs)

        first = self.runner(lose)
        with self.assertRaises(KeyboardInterrupt) as caught:
            section16.reverb_hold(first)
        self.assertIs(caught.exception, original)
        errors = first.read_json("16/reverb-hold.json", {})["acquisition_errors"]
        self.assertIn("restore: put interrupted", errors)
        self.assertIn("restore retry: 129", errors)
        second = self.runner(self.send)
        section16.reverb_hold(second)
        second.device.lua_value.assert_not_called()
        self.assertEqual(list(map(float, self.values())), [1, .47])

    def test_ordinary_complete_case_retires_only_its_own_snapshot(self):
        runner = self.runner(self.send)
        runner.device.lua_value = lambda expr: self.lua("print(" + expr + ")").strip()
        with patch.multiple(section16, unfrozen_tail=Mock(return_value=[{}, {}]),
                            frozen_hold=Mock(return_value=[{}, {}]), live_with_controls=Mock(),
                            click_proof=Mock(return_value=[{}, {}])):
            section16.reverb_hold(runner)
        out = runner.read_json("16/reverb-hold.json", {})
        self.assertNotIn("acquisition_errors", out)
        self.assertEqual(set(out["live_captures"]), {"0", "1"})
        self.assertEqual(out["parameter_snapshot"]["count"], 288)
        self.assertEqual(self.values()[-1], "-")
        self.assertEqual(float(self.values()[0]), .47)
        self.assertEqual(self.lua("print(rig_owner4,rig_snapshot16,rig_restored16.token)").split(),
                         ["nil", "nil", out["parameter_snapshot"]["token"]])

    def test_live_owner_and_unknown_snapshot_are_left_intact(self):
        first = self.runner(self.send)
        def nested(expr):
            for folder in ("first", "other"):
                second = self.runner(self.send, folder)
                section16.reverb_moves(second)
                second.device.lua_value.assert_not_called()
                self.assertEqual(list(map(float, self.values())), [1, .47])
            raise OSError("end first acquisition")
        first.device.lua_value = nested
        section16.reverb_hold(first)
        self.assertEqual(float(self.values()[0]), .47)
        self.lua("rig_kept4={reverb_mix=0.22}")
        foreign = self.runner(self.send)
        section16.reverb_hold(foreign)
        foreign.device.lua_value.assert_not_called()
        self.assertEqual(list(map(float, self.values())), [.47, .22])
