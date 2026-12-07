"""What can harm the player's data or leave the device changed (F20 of the
final review before 4.0): every check runs on stand-ins, with no device."""
import ast
import glob
import json
import os
import tempfile
import unittest
from unittest.mock import patch

import norns
import sections

HERE = os.path.dirname(os.path.abspath(__file__))
WINDOW = "strata-kept-2026-12-06"


class Sent(Exception):
    """A step reached the device: a change, or a read before its refusal."""


class Untouchable:
    """Every attribute but those given is a use of the device."""
    def __init__(self, name, **allowed):
        self._name = name
        self.__dict__.update(allowed)

    def __getattr__(self, attribute):
        raise Sent("%s.%s" % (self._name, attribute))


def inside_window(case):
    """For a test of what a windowed step does inside the set-aside window
    (#1792): its stand-in rig passes the window check, which SetAsideWindow
    tests on its own."""
    patcher = patch.object(norns, "require_window", lambda rig, what: WINDOW)
    patcher.start()
    case.addCleanup(patcher.stop)


def stand_in(out, window, ssh=None):
    """A rig whose expected.json names `window` (None: no window open):
    it reads its bookkeeping and logs; anything else raises Sent."""
    import rig as rig_module
    rig_module.Rig("offline", out).write_json_atomic("expected.json",
                                                     {"commit": "0d3804bc", "drafts": None, "set_aside": window})

    def read_json(name, default):
        path = os.path.join(out, name)
        if not os.path.exists(path):
            return default
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    device = Untouchable("device", ssh=ssh) if ssh else Untouchable("device")
    return Untouchable("rig", out=out, device=device, read_json=read_json, log=lambda *a, **k: None)


# Every function of the rig that sends a factory set load or a buffer slot's
# load, take, save or clear (found by DataWriters below), with what keeps the
# player's data: "window" (its step is in sections.WINDOWED and refuses
# outside the set-aside window), or why it needs none.
DATA_WRITERS = {
    "late.py load_trial": "window",
    "late.py take_trial": "window",
    "late.py late_take": "window",
    "section1388.py run_one": "window",
    "section1388.py load_steps_proof": "window",
    "section1388.py load_steps": "window",
    "section1388.py load_gaps": "window",
    "section1388.py fresh": "window",
    "section1391.py factory_workload": "window",
    "section16.py measure_standard": "not a slot: FX's reverb freeze (ALT+K3)",
    "section17.py collect_events": "window",
    "section17.py save": "window",
    "section17.py load": "window",
    "section17.py session_take": "window",
    "section17.py tour_stop": "window",
    "section17.py load_set": "window",
    "section3.py take_save": "window",
    "section3.py pitch_44k": "window",
    "section3.py long_save": "window",
    "section3.py save_latency": "window",
    "section4.py end": "window",
    "section4.py load": "window",
    "section7.py cm3": "window",
    "section7.py save_take": "window",
    "section7.py load_xruns": "window",
    "section8_load.py phase": "its step (record_load) opens its own window",
    "section8_load.py measure": "its step (record_load) opens its own window",
    "section8_timing.py clear_slot": "an empty slot 8 only, its files kept (record_timing)",
    "section8_timing.py drums_capture": "an empty slot 8 only, its files kept (record_timing)",
    "sections.py soak": "window",
}
WRITES = ("factory.load(", "f.load(", "load_buffer(", "clear_buffer(", "record_buffer(", "save_buffer(", "press(3")


class SetAsideWindow(unittest.TestCase):
    """#1792: a step that loads a factory set or replaces a buffer slot
    refuses outside the rig's set-aside window, before it reaches the device."""

    def refused(self, call, window=None, ssh=None):
        with tempfile.TemporaryDirectory() as out:
            rig = stand_in(out, window, ssh)
            with self.assertRaises(norns.RigError) as caught:
                call(rig)
            return str(caught.exception)

    def test_each_windowed_step_refuses_with_no_window_open(self):
        self.assertTrue(sections.WINDOWED <= set(sections.STEPS))
        for name in sorted(sections.WINDOWED):
            with self.subTest(step=name):
                text = self.refused(sections.STEPS[name])
                self.assertIn("set-aside window", text)
                self.assertIn(name, text)

    def test_the_soak_and_the_set_load_refuse_with_no_window_open(self):
        import section17
        import section1391
        for name, call in (("soak", lambda rig: sections.soak(rig, 1.0)),
                           ("set load", lambda rig: section17.load_set(rig, "tide")),
                           ("set load", lambda rig: section1391.factory_workload(rig, "cuts"))):
            with self.subTest(call=name):
                self.assertIn("set-aside window", self.refused(call))

    def test_a_window_whose_folder_is_gone_from_the_device_refuses(self):
        sent = []

        def ssh(command, **_):
            sent.append(command)
            raise norns.RigError("test -d failed")
        text = self.refused(sections.STEPS["each_set"], WINDOW, ssh)
        self.assertIn(WINDOW, text)
        self.assertEqual(sent, ["test -d dust/data/%s && test -d dust/data/strata" % WINDOW])

    def test_an_open_window_on_the_device_lets_the_step_go_on(self):
        with tempfile.TemporaryDirectory() as out:
            rig = stand_in(out, WINDOW, ssh=lambda command, **_: "")
            self.assertEqual(norns.require_window(rig, "each_set"), WINDOW)
            for window in (True, "strata-kept-today", "../strata"):
                rig = stand_in(out, window, ssh=lambda command, **_: "")
                with self.assertRaises(norns.RigError):
                    norns.require_window(rig, "each_set")

    def test_a_step_whose_events_write_nothing_needs_no_window(self):
        import section1391
        import section17
        import trace1391
        for name, call in (("counts", lambda rig: section17.drops_by_event(rig, "reload,scenes,freeze")),
                           ("socket_trace", lambda rig: trace1391.socket_trace(rig, "switches,at_once")),
                           ("gated", lambda rig: section1391.gated(rig, "fast source switches"))):
            with self.subTest(step=name):
                with tempfile.TemporaryDirectory() as out:
                    with self.assertRaises(Sent):  # past the guard, on to the device
                        call(stand_in(out, None))
        for name, call in (("counts", lambda rig: section17.drops_by_event(rig, "reload,set:tide")),
                           ("counts", lambda rig: section17.drops_by_event(rig, "restart,take")),
                           ("socket_trace", lambda rig: trace1391.socket_trace(rig, "switches,cuts")),
                           ("gated", lambda rig: section1391.gated(rig, "set load (tide)"))):
            with self.subTest(step=name, writes=True):
                self.assertIn("set-aside window", self.refused(call))


class DataWriters(unittest.TestCase):
    def test_every_function_sending_a_set_load_or_slot_write_is_classified(self):
        found = set()
        for path in sorted(glob.glob(os.path.join(HERE, "*.py"))):
            name = os.path.basename(path)
            if name.startswith("test") or name == "tests.py":
                continue
            with open(path, encoding="utf-8") as handle:
                tree = ast.parse(handle.read())
            for node in ast.walk(tree):
                if isinstance(node, ast.FunctionDef):
                    texts = [n.value for n in ast.walk(node) if isinstance(n, ast.Constant) and isinstance(n.value, str)]
                    if any(write in text for text in texts for write in WRITES):
                        found.add("%s %s" % (name, node.name))
        self.assertEqual(sorted(found - set(DATA_WRITERS)), [], "classify each new writer in DATA_WRITERS")
        self.assertEqual(sorted(set(DATA_WRITERS) - found), [], "a writer listed that no longer writes")


if __name__ == "__main__":
    unittest.main()
