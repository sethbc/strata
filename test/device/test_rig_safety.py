"""What can harm the player's data or leave the device changed (F20 of the
final review before 4.0): every check runs on stand-ins, with no device."""
import ast
import glob
import json
import os
import tempfile
import unittest
from unittest.mock import Mock, patch

import norns
import rig as rig_module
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


# Each removal of state outside Strata's session (sclang's process, which
# outlives every script load), with the line that acknowledges it (#1796)
REMOVALS = {
    "ECHO_OFF": "rig: echo off",
    "VOICE_WATCH_OFF": "rig: voice watch off",
    "SC_TRACE_OFF": "rig-trace off",
    "SOURCE_OFF": "rig-source-off",
    "SC_TICK_OFF": "rig-tick off",
    "SC_LEFTOVERS_OFF": "rig-leftovers off",
    "SC_HITS_OFF": "rig-hits off",
    "MARK_OFF": "rig-marker-off",
    "SC_OFF": "rig8 meter off",
}
# a call that checks its own acknowledgement
OWN_CHECKS = {"section8.py stop_ticker"}


def own_nodes(function):
    """A function's nodes, without those of the functions defined in it."""
    pending = list(ast.iter_child_nodes(function))
    while pending:
        node = pending.pop()
        yield node
        if not isinstance(node, (ast.FunctionDef, ast.AsyncFunctionDef)):
            pending.extend(ast.iter_child_nodes(node))


def swallowing_device():
    """The rig's real norns.Device against a REPL that takes each message
    and never answers (one end of a local socketpair: no network)."""
    import socket
    peers = []

    def connection(address, timeout=None):
        mine, theirs = socket.socketpair()
        peers.append(theirs)
        return mine
    patches = [patch.object(norns.socket, "create_connection", connection),
               patch.object(norns.repl, "handshake", lambda sock, host, port: b"")]
    return norns.Device("norns"), patches, peers


class Acknowledged(unittest.TestCase):
    """#1796: a put-back or removal outside Strata's session counts as done
    only when the device acknowledged it."""

    def test_a_removal_whose_reply_is_lost_raises(self):
        import rig as rig_module
        import section1388
        import section1391
        import section17
        import section3
        import section7
        import section8_load
        import section8_timing
        import trace1391
        texts = {"ECHO_OFF": section3.ECHO_OFF, "VOICE_WATCH_OFF": section17.VOICE_WATCH_OFF,
                 "SC_TRACE_OFF": trace1391.SC_TRACE_OFF, "SOURCE_OFF": section7.SOURCE_OFF,
                 "SC_TICK_OFF": section1388.SC_TICK_OFF, "SC_LEFTOVERS_OFF": rig_module.SC_LEFTOVERS_OFF,
                 "SC_HITS_OFF": section1391.SC_HITS_OFF, "MARK_OFF": section8_timing.MARK_OFF,
                 "SC_OFF": section8_load.SC_OFF}
        device, patches, peers = swallowing_device()
        for active in patches:
            active.start()
            self.addCleanup(active.stop)
        try:
            for name, line in REMOVALS.items():
                with self.subTest(removal=name):
                    self.assertIn(line, texts[name])
                    with self.assertRaises(norns.RigError) as caught:
                        norns.sc_confirmed(device, texts[name], line, name, wait=0.2)
                    self.assertIn(name, str(caught.exception))
        finally:
            for peer in peers:
                peer.close()
        reply = "OSCdef ...\nrig-trace off\n"
        self.assertEqual(norns.sc_confirmed(Untouchable("device", sc=lambda text, wait, until: reply),
                                            "x", "rig-trace off", "the trace"), reply)
        with self.assertRaises(norns.RigError):  # the line echoed inside the code is no acknowledgement
            norns.sc_confirmed(Untouchable("device", sc=lambda text, wait, until: 'postln("rig-trace off")\n'),
                               "x", "rig-trace off", "the trace")

    def test_every_removal_goes_through_the_acknowledging_helper(self):
        found = []
        for path in sorted(glob.glob(os.path.join(HERE, "*.py"))):
            name = os.path.basename(path)
            if name.startswith("test") or name == "tests.py":
                continue
            with open(path, encoding="utf-8") as handle:
                tree = ast.parse(handle.read())
            for function in [n for n in ast.walk(tree) if isinstance(n, ast.FunctionDef)]:
                for call in [n for n in own_nodes(function) if isinstance(n, ast.Call)]:
                    named = [a.id if isinstance(a, ast.Name) else a.attr for a in call.args
                             if isinstance(a, (ast.Name, ast.Attribute))]
                    removal = [n for n in named if n in REMOVALS]
                    if not removal or "%s %s" % (name, function.name) in OWN_CHECKS:
                        continue
                    helper = isinstance(call.func, ast.Attribute) and call.func.attr == "sc_confirmed" or (
                        isinstance(call.func, ast.Attribute) and call.func.attr == "callback" and call.args
                        and isinstance(call.args[0], ast.Attribute) and call.args[0].attr == "sc_confirmed")
                    line = [a.value for a in call.args if isinstance(a, ast.Constant)]
                    found.append((name, function.name, removal[0]))
                    self.assertTrue(helper, "%s %s sends %s without its acknowledgement" % (name, function.name, removal[0]))
                    self.assertEqual(line[:1], [REMOVALS[removal[0]]], (name, function.name))
        self.assertGreaterEqual(len(found), 8, found)

    def test_no_removal_s_reply_is_discarded(self):
        """Every use of a removal (a module constant named *_OFF) hands the
        reply to a call that checks it: a new removal cannot slip in."""
        checkers = {"sc_confirmed", "confirmed", "counter_command", "observer", "reply_line"}
        # a removal handed on in a tuple to a checker in the same function
        handed_on = {"section17.py counting_off": "counter_command"}
        found = []
        for path in sorted(glob.glob(os.path.join(HERE, "*.py"))):
            name = os.path.basename(path)
            if name.startswith("test") or name == "tests.py":
                continue
            with open(path, encoding="utf-8") as handle:
                tree = ast.parse(handle.read())
            parents = {child: node for node in ast.walk(tree) for child in ast.iter_child_nodes(node)}
            for node in ast.walk(tree):
                named = node.id if isinstance(node, ast.Name) else node.attr if isinstance(node, ast.Attribute) else ""
                if not named.endswith("_OFF") or not isinstance(getattr(node, "ctx", None), ast.Load):
                    continue
                function = node
                while function is not None and not isinstance(function, ast.FunctionDef):
                    function = parents.get(function)
                where = "%s %s" % (name, function.name if function else "(module)")
                found.append((where, named))
                if where in handed_on:
                    self.assertIn(handed_on[where], ast.unparse(function), where)
                    continue
                if where in OWN_CHECKS:  # reads the reply and raises without its line
                    self.assertIn("raise norns.RigError", ast.unparse(function), where)
                    continue
                call = parents.get(node)
                if isinstance(call, ast.Call) and isinstance(call.func, ast.Attribute) and call.func.attr in ("sc", "lua"):
                    call = parents.get(call)  # device.sc(X_OFF, ...) itself handed to a checker
                func = getattr(call, "func", None)
                called = func.attr if isinstance(func, ast.Attribute) else getattr(func, "id", None)
                if called == "callback" and call.args:  # stack.callback(checker, ...): run later, still checked
                    first = call.args[0]
                    called = first.attr if isinstance(first, ast.Attribute) else getattr(first, "id", None)
                self.assertIn(called, checkers, "%s sends %s and discards its reply" % (where, named))
        self.assertGreaterEqual(len(found), 12, found)

    def softcut(self, reply, level):
        import technique3
        sent = []

        def lua(text, wait=5.0, until=None):
            sent.append(text)
            return reply
        device = Untouchable("device", lua=lua, lua_value=lambda expression, **_: level)
        technique3.stop(Untouchable("rig", device=device), "-inf")
        return sent

    def test_technique3_s_level_put_back_counts_only_when_matron_answered_and_holds_it(self):
        sent = self.softcut("rig-softcut off\n", "-inf")
        self.assertIn('params:set("softcut_level", -math.huge)', sent[0])
        for reply, level in (("", "-inf"), ("rig:1: attempt to call a nil value\n", "-inf"),
                             ("rig-softcut off\n", "-12.0"), ("rig-softcut off\n", "0.0")):
            with self.subTest(reply=reply, level=level):
                with self.assertRaises(norns.RigError):
                    self.softcut(reply, level)

    def test_technique3_s_proof_puts_the_voice_back_when_the_level_is_unconfirmed(self):
        import technique3
        reports = []
        rig = Untouchable("rig", report=lambda text, kind: reports.append(text) or {},
                          device=Untouchable("device", ssh=lambda command, **_: (0, ""),
                                             lua=lambda text, **_: "",
                                             lua_value=lambda expression, **_: "-inf"))
        with patch.object(technique3, "make_signals", lambda rig: {"tone48": "/x.wav"}), \
                patch.object(technique3, "input_voice", lambda rig: ["1", "0.0", "0.0"]), \
                patch.object(technique3, "play", lambda rig, path, seconds: "-inf"), \
                patch.object(technique3, "reading", lambda rig, name: {"silent": True}), \
                patch.object(technique3.time, "sleep", lambda seconds: None):
            with self.assertRaises(norns.RigError):
                technique3.proof(rig)
        self.assertEqual(len(reports), 1)
        self.assertIn('params:set("v1_source", 1)', reports[0])

    def test_a_run_refuses_to_start_while_an_earlier_run_s_outside_state_stays_changed(self):
        import rig as rig_module
        import startup
        original = {"virmidi": False, "cpus": [["ondemand", 1200000]], "connections": []}
        stuck = {"virmidi": False, "cpus": [["performance", 600000]], "connections": []}
        with tempfile.TemporaryDirectory() as out:
            rig = rig_module.Rig("offline", out)
            sent = []
            with patch.object(rig, "outside_original", lambda: original), \
                    patch.object(startup, "snapshot_outside", lambda device: dict(stuck)), \
                    patch.object(rig.device, "ssh", lambda command, check=True, **_: sent.append(command) or (1, "")):
                with self.assertRaises(norns.RigError) as caught:
                    rig.begin_locked()
            self.assertIn("cpu0", str(caught.exception))
            self.assertTrue(any("scaling_max_freq" in command for command in sent))
            with patch.object(rig, "outside_original", lambda: original), \
                    patch.object(startup, "snapshot_outside", Mock(side_effect=[dict(stuck), dict(original)])), \
                    patch.object(rig.device, "ssh", lambda command, check=True, **_: (0, "")):
                rig.begin_locked()


class RemovedOnEveryExit(unittest.TestCase):
    """#1793: a step's sclang hook comes out on every exit after it went in."""

    def setUp(self):
        inside_window(self)

    def device(self, fail):
        """A device recording what it is sent; `fail(kind, text)` raises
        where the step is to be cut short; each removal acknowledged."""
        sent = []

        def sc(text, wait=5.0, until=None):
            sent.append(("sc", text))
            fail("sc", text)
            return until + "\n" if until else ""

        def lua(text, wait=5.0, until=None):
            sent.append(("lua", text))
            fail("lua", text)
            return ""

        def sc_value(expression, **_):
            sent.append(("sc_value", expression))
            fail("sc_value", expression)
            return "0.001"
        device = Untouchable("device", sc=sc, lua=lua, sc_value=sc_value, ssh=lambda command, **_: "",
                             lua_value=lambda expression, **_: "16")
        return device, sent

    def test_save_latency_removes_the_save_bench_when_a_trial_raises(self):
        import section3

        def lost_wait(kind, text):
            if kind == "sc_value" and "writeChunkWait" in text:
                raise norns.RigError("sclang REPL did not answer")

        def lost_load(kind, text):
            if kind == "lua" and "dofile" in text:
                raise norns.RigError("matron REPL did not answer")
        for fail in (lost_wait, lost_load):
            with self.subTest(fail=fail.__name__), tempfile.TemporaryDirectory() as out:
                device, sent = self.device(fail)
                rig = Untouchable("rig", device=device, folder=lambda name: out,
                                  report=lambda text, kind: {}, log=lambda *a: None)
                with patch.object(section3, "wait_loaded", lambda rig, slot, limit=120: (1.0, "loaded")), \
                        patch.object(section3.time, "sleep", lambda seconds: None):
                    with self.assertRaisesRegex(norns.RigError, "did not answer"):
                        section3.save_latency(rig, "1", "1")
                self.assertIn(("sc", section3.ECHO_OFF), sent)
                self.assertIn(("lua", "save_trial = nil"), sent)
                self.assertGreater(sent.index(("sc", section3.ECHO_OFF)), sent.index(("sc", section3.ECHO_ON)))

    def test_first_run_removes_its_voice_watch_when_the_load_raises(self):
        import section17
        with tempfile.TemporaryDirectory() as out:
            device, sent = self.device(lambda kind, text: None)

            def load_script(**_):
                raise norns.RigError("no engine")
            rig = Untouchable("rig", device=device, out=out, log=lambda *a: None, listen=lambda section: [],
                              device_sh=lambda *a, **k: (0, "kept dust/data/strata-kept-2026-12-07"),
                              write_evidence=lambda *a: None, verdict=lambda *a, **k: None,
                              set_aside_window=lambda kept: None, save_json=lambda *a, **k: None,
                              record_start=lambda *a, **k: {}, load_script=load_script)
            with patch.object(section17, "drops", lambda rig: {}), \
                    patch.object(section17, "data_sums", lambda rig, folder=None: {}), \
                    patch.object(section17, "mark_offset", lambda rig, handle: 0.0), \
                    patch.object(section17.time, "sleep", lambda seconds: None):
                with self.assertRaisesRegex(norns.RigError, "no engine"):
                    section17.first_run(rig, "10")
            self.assertIn(("sc", section17.VOICE_WATCH_ON), sent)
            self.assertIn(("sc", section17.VOICE_WATCH_OFF), sent)

    def test_a_run_s_start_removes_a_killed_run_s_save_bench_and_voice_watch(self):
        import rig as rig_module
        for part in ("OSCdef.all[\\strataSaveBench]", "OSCdef.all[\\rigVoiceOn]", "writeChunkWait = 0.001",
                     "OSCdef.all[\\rig8mark]", "~rig8lead = nil"):
            self.assertIn(part, rig_module.SC_LEFTOVERS_OFF)


class MidnightWindow(unittest.TestCase):
    """#1794: a window the rig opened closes on a later day too."""

    def setUp(self):
        # the backup settled before the close is DeviceFiles' (tests.py); these rigs have no device
        active = patch.object(rig_module, "settle_kept_files", lambda rig: None)
        active.start()
        self.addCleanup(active.stop)

    YESTERDAY = "2026-12-06"
    VALUE = "3141592653"

    def rig(self, out, window, answers):
        """A rig whose expected.json names `window` and whose device.sh
        answers each argument list from `answers` (tuple -> (status, text))."""
        stand_in(out, window)
        calls = []

        def device_sh(*arguments, timeout=300):
            calls.append(arguments)
            return answers[arguments]
        rig = rig_module.Rig("offline", out)
        rig.device_sh = device_sh
        return rig, calls

    def answers(self, day):
        kept = "dust/data/strata-kept-" + day
        return {
            ("restore",): (1, "%s was set aside on %s, not today, so dust/data/strata may hold the player's own "
                              "files since; nothing was touched. To restore it anyway, in two steps: restore "
                              "--kept %s lists the files ..." % (kept, day, day)),
            ("restore", "--kept", day): (1, "dust/data/strata now holds (modified, name):\n  %s 23:58  scenes.data\n"
                                            "%s is from %s, not today; nothing was removed or renamed. To copy what "
                                            "is listed above to this workstation and then restore %s: "
                                            "tools/factory/device.sh restore --kept %s --confirm %s [--copy-to <new dir>]"
                                         % (day, kept, day, kept, day, self.VALUE)),
            ("restore", "--kept", day, "--confirm", self.VALUE): (0, "removing the first run's dust/data/strata\n"
                                                                     "restored %s" % kept),
        }

    def test_yesterday_s_window_is_closed_with_the_listing_and_its_value(self):
        with tempfile.TemporaryDirectory() as out:
            rig, calls = self.rig(out, "strata-kept-" + self.YESTERDAY, self.answers(self.YESTERDAY))
            status, text = rig_module.restore_window(rig)
            self.assertEqual(status, 0, text)
            self.assertEqual(calls, [("restore",), ("restore", "--kept", self.YESTERDAY),
                                     ("restore", "--kept", self.YESTERDAY, "--confirm", self.VALUE)])
            self.assertIn("restored dust/data/strata-kept-" + self.YESTERDAY, text)
            self.assertIn("not today", text)  # the whole exchange is kept for the evidence

    def test_today_s_window_takes_the_plain_restore_alone(self):
        with tempfile.TemporaryDirectory() as out:
            rig, calls = self.rig(out, "strata-kept-2026-12-07", {("restore",): (0, "restored")})
            self.assertEqual(rig_module.restore_window(rig), (0, "restored"))
            self.assertEqual(calls, [("restore",)])

    def test_a_kept_folder_the_rig_did_not_open_is_never_confirmed(self):
        for window in (None, "strata-kept-2026-12-05", "../strata"):
            with self.subTest(window=window), tempfile.TemporaryDirectory() as out:
                rig, calls = self.rig(out, window, self.answers(self.YESTERDAY))
                status, text = rig_module.restore_window(rig)
                self.assertEqual(status, 1)
                self.assertEqual(calls, [("restore",)])
                # the stop names the by-hand form
                self.assertIn("restore --kept %s" % self.YESTERDAY, text)

    def test_a_listing_without_its_value_stops_naming_the_by_hand_command(self):
        answers = self.answers(self.YESTERDAY)
        answers[("restore", "--kept", self.YESTERDAY)] = (1, "could not list dust/data/strata; nothing was touched")
        with tempfile.TemporaryDirectory() as out:
            rig, calls = self.rig(out, "strata-kept-" + self.YESTERDAY, answers)
            status, text = rig_module.restore_window(rig)
            self.assertNotEqual(status, 0)
            self.assertEqual(len(calls), 2)
            self.assertIn("tools/factory/device.sh restore --kept %s" % self.YESTERDAY, text)

    def test_the_phrases_read_are_device_sh_s_own(self):
        helper = open(os.path.join(HERE, "..", "..", "tools", "factory", "device.sh"), encoding="utf-8").read()
        self.assertIn('was set aside on $date, not today', helper)
        self.assertIn('restore --kept $date --confirm $value', helper)

    def test_every_close_of_the_window_goes_through_restore_window(self):
        for path in sorted(glob.glob(os.path.join(HERE, "*.py"))):
            if os.path.basename(path).startswith("test") or path.endswith(os.sep + "rig.py"):
                continue
            with open(path, encoding="utf-8") as source:
                text = source.read()
            self.assertNotRegex(text, r"device_sh\(\s*\"restore\"", path)
        import landing10
        import section8_load
        import section17
        for module in (section17, landing10, section8_load):
            with open(module.__file__, encoding="utf-8") as source:
                self.assertIn("restore_window(rig", source.read(), module.__name__)


class TraceAfterReload(unittest.TestCase):
    """#1797: the trace puts a command's function back only on the OSCdef it wrapped."""

    def test_the_trace_keeps_each_function_with_the_oscdef_it_wrapped(self):
        import trace1391
        self.assertIn("~rigTraceWrapped[key] = [def, f]", trace1391.SC_TRACE_ON)
        # a stored function whose OSCdef was freed and made again is dropped, never written back
        drop = trace1391.SC_TRACE_ON.index("~rigTraceWrapped.removeAt(key)")
        self.assertLess(drop, trace1391.SC_TRACE_ON.index("OSCdef.all.keysValuesDo"))
        self.assertNotIn("prFunc_(f)", trace1391.SC_TRACE_OFF)
        self.assertIn("OSCdef.all[key] === pair[0]", trace1391.SC_TRACE_OFF)


if __name__ == "__main__":
    unittest.main()
