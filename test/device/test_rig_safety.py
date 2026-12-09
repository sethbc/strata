"""What can harm the player's data or leave the device changed (F20 of the
final review before 4.0): every check runs on stand-ins, with no device."""
import ast
import contextlib
import glob
import io
import json
import os
import re
import tempfile
import time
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
    patcher = patch.object(norns, "require_window", lambda rig, what, writes=None: WINDOW)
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
    # the Lua and sclang the rig sends (#1792 review), and the functions that send them
    "driver.lua rig.file_offset": "an empty slot only, its files kept (file_start)",
    "driver.lua rig.finish_file_start": "an empty slot only, its files kept (file_start)",
    "section8.py offset_trial": "an empty slot only, its files kept (file_start)",
    "section8.py matron": "an empty slot only, its files kept (file_start)",
    "section8.py file_start_cleanup": "an empty slot only, its files kept (file_start)",
    "section8.py clear_slot": "an empty slot only, its files kept (file_start)",
    "late.py late_load_start": "window",
    "late.py finish_slot": "window",
    "late_start.lua (chunk)": "window",
    "late.py start_reader": "window",
    "late_start.scd (chunk)": "window",
    "late.py start_trace": "window",
    "sliced_link_fixture.lua F.load": "an empty slot 8 only, its files kept (the sliced Link fixture)",
    "sliced_link_fixture.lua restore_owned": "an empty slot 8 only, its files kept (the sliced Link fixture)",
    "sliced_link_fixture.py __enter__": "an empty slot 8 only, its files kept (the sliced Link fixture)",
    "sliced_link_fixture.py restore": "an empty slot 8 only, its files kept (the sliced Link fixture)",
    "sliced_link_render.scd (chunk)": "not the device: the engine check's own local server",
    "sliced_link_render.py render": "not the device: the engine check's own local server",
    "voice_preset.lua open_slot": "not a slot: VOICE's preset keys, voices.data kept (voice_preset)",
    "voice_preset.lua probe.save": "not a slot: VOICE's preset keys, voices.data kept (voice_preset)",
    "voice_preset.lua probe.apply": "not a slot: VOICE's preset keys, voices.data kept (voice_preset)",
    "section13.py install": "not a slot: VOICE's preset keys, voices.data kept (voice_preset)",
    "vport_gestures.lua grid_run": "not a slot: grid key 3 of a gesture (proof5 checks the window itself)",
    "technique5.py proof": "window (checked by the step itself)",
    # module-level Lua and sclang texts, and the functions that send them (#1792 round 2)
    "section12.py SETUP": "window (transients_time checks it itself), an empty slot only",
    "section12.py PUT_BACK": "window (transients_time checks it itself), an empty slot only",
    "section12.py transients_time": "window (checked by the step itself)",
    "section12.py restore_fixture": "window (transients_time checks it itself)",
    "section3.py TURNS_DURING_SAVE": "window (sent by long_save and section7's save_take)",
    "sections.py SOAK_SAVE_SEND": "window (sent by the soak's soak_save, #2050)",
    "sections.py soak_save": "window (called only by the soak, which refuses outside it)",
    "section8_timing.py SYNC_ARM": "an empty slot 8 only, its files kept (record_timing)",
    "section8_timing.py sync_capture": "an empty slot 8 only, its files kept (record_timing)",
    # an engine method called directly in sent text (#1792 round 3)
    "load-steps.scd (chunk)": "window (load_steps and load_steps_proof, each checking it itself)",
    "section1388.py probe_text": "window (load_steps and load_steps_proof, each checking it itself)",
}
# Writers the sweep cannot see (a call of a writing Python function in another module, a write built at run time,
# a constant imported or reached through an alias or a class attribute), listed by hand: the path each writes, what
# keeps the player's data, and the stand-in test of its guard. The sweep's test never compares them;
# hand_writer_problems holds each to a real top-level function the sweep does not find, with all three (#2046)
HAND_WRITERS = {
    "link_clock.py marker_takes": {
        "writes": "slot 8 (section8_timing.sync_capture's take) and late.KEPT's side files (dust/data/strata/buf8.peaks "
                  "and buffers.data, dust/audio/strata/scratch/buf8.wav), kept by norns.keep_files first",
        "reason": "an empty slot 8 only, refused before anything is kept or recorded; its files kept (link_clock record)",
        "test": "test_link_clock_s_takes_refuse_a_slot_8_that_is_not_empty"},
    "link_clock.py run_clock": {
        "writes": "slot 8, through marker_takes in record mode",
        "reason": "record mode: an empty slot 8 only, refused before the clock is read (link_clock record)",
        "test": "test_link_clock_s_takes_refuse_a_slot_8_that_is_not_empty"},
}


def hand_writer_problems(entry, record, found):
    """What a HAND_WRITERS entry lacks (#2046): a real top-level function
    the sweep does not find and DATA_WRITERS does not list, the path it
    writes, a reason, and a stand-in test of its guard in this file."""
    problems = []
    file, _, name = entry.partition(" ")
    path = os.path.join(HERE, file)
    if not os.path.isfile(path):
        problems.append("no file %s" % file)
    else:
        with open(path, encoding="utf-8") as handle:
            tree = ast.parse(handle.read())
        if name not in [node.name for node in tree.body if isinstance(node, ast.FunctionDef)]:
            problems.append("no top-level function %s in %s" % (name, file))
    if entry in found or entry in DATA_WRITERS:
        problems.append("the sweep finds %s: list it in DATA_WRITERS, not here" % entry)
    if not isinstance(record, dict):
        return problems + ["not a record (writes, reason, test): %r" % (record,)]
    for field in ("writes", "reason", "test"):
        if not isinstance(record.get(field), str) or not record[field].strip():
            problems.append("no %s" % field)
    test = record.get("test") or ""
    if test.strip() and not (test.startswith("test_") and any(
            isinstance(value, type) and issubclass(value, unittest.TestCase) and callable(getattr(value, test, None))
            for value in globals().values())):
        problems.append("no test %s in test_rig_safety.py" % test)
    return problems


WRITES = ("factory.load(", "f.load(", "load_buffer(", "clear_buffer(", "record_buffer(", "save_buffer(", "press(3")
# the engine commands an sclang script sends for the same writes
SC_WRITES = ("\\loadBuffer", "\\clearBuffer", "\\recordBuffer", "\\saveBuffer", "/command/loadBuffer",
             "/command/clearBuffer", "/command/recordBuffer", "/command/saveBuffer")
# the engine's own methods behind them, called directly in sent text
# (load-steps.scd's e.loadSlot), and the Lua engine commands
SC_WRITES += tuple("." + method + "(" for method in (
    "loadSlot", "clearSlot", "recordSlot", "saveSlot", "writeSlot",
    "loadBuffer", "clearBuffer", "recordBuffer", "saveBuffer"))


def script_chunks(name, text):
    """A Lua or sclang file the rig sends, by top-level function (the rest of
    the file as "(chunk)"), comments left out."""
    if name.endswith(".lua"):
        text = re.sub(r"--\[\[.*?\]\]|--[^\n]*", "", text, flags=re.S)
    else:
        text = re.sub(r"/\*.*?\*/|//[^\n]*", "", text, flags=re.S)
    chunks, outside, position = {}, [], 0
    for match in re.finditer(r"^(?:local\s+)?function\s+([\w.:]+)\s*\(.*?^end\b", text, re.M | re.S):
        outside.append(text[position:match.start()])
        chunks[match.group(1)] = match.group(0)
        position = match.end()
    outside.append(text[position:])
    chunks["(chunk)"] = "".join(outside)
    return chunks


def sweep_sources(scripts, modules):
    """Every writer in the given texts (DataWriters): `scripts` maps each Lua
    or sclang file the rig sends to its text, `modules` each rig module to
    its Python source."""
    found = set()
    # the Lua and sclang files the rig sends: each function that writes
    for name, text in scripts.items():
        for function, chunk in script_chunks(name, text).items():
            if any(write in chunk for write in WRITES + SC_WRITES):
                found.add("%s %s" % (name, function))
    # what sends them: a call of a writing global (rig.file_offset(...)),
    # or the file itself (its name, or a module name that holds its path)
    calls = {key.split()[1] + "(" for key in found if key.split()[1].startswith("rig.")}
    files = {key.split()[0] for key in found if not key.split()[1].startswith("rig.")}
    writes = WRITES + SC_WRITES
    trees = {name: ast.parse(source) for name, source in modules.items()}
    # a module-level text that writes (a Lua chunk or an sclang line held in
    # a constant), by module: sent by any function that names it
    constants = {}
    for name, tree in trees.items():
        for node in tree.body:
            if isinstance(node, (ast.Assign, ast.AnnAssign)) and node.value is not None:
                texts = [n.value for n in ast.walk(node.value) if isinstance(n, ast.Constant) and isinstance(n.value, str)]
                if any(write in text for text in texts for write in writes):
                    targets = node.targets if isinstance(node, ast.Assign) else [node.target]
                    for target in targets:
                        if isinstance(target, ast.Name):
                            constants.setdefault(name[:-3], set()).add(target.id)
                            found.add("%s %s" % (name, target.id))
    for name, tree in trees.items():
        own = constants.get(name[:-3], set())
        twin = {name[:-3] + ".lua", name[:-3] + ".scd"} & files
        paths = set()
        for node in tree.body:
            if isinstance(node, ast.Assign):
                value = ast.unparse(node.value)
                if any(file in value for file in files) or (twin and "with_suffix" in value):
                    paths.update(target.id for target in node.targets if isinstance(target, ast.Name))
        for node in ast.walk(tree):
            if isinstance(node, ast.FunctionDef):
                texts = [n.value for n in ast.walk(node) if isinstance(n, ast.Constant) and isinstance(n.value, str)]
                used = {n.id for n in ast.walk(node) if isinstance(n, ast.Name)}
                named = {n.attr for n in ast.walk(node) if isinstance(n, ast.Attribute) and isinstance(n.value, ast.Name)
                         and n.attr in constants.get(n.value.id, ())}
                if (any(write in text for text in texts for write in writes)
                        or any(mark in text for text in texts for mark in calls | files) or used & (paths | own) or named):
                    found.add("%s %s" % (name, node.name))
    return found


def rig_sources():
    """The rig's own texts for sweep_sources: every Lua and sclang file in
    test/device, and every module but the tests."""
    scripts, modules = {}, {}
    for path in sorted(glob.glob(os.path.join(HERE, "*.lua")) + glob.glob(os.path.join(HERE, "*.scd"))):
        with open(path, encoding="utf-8") as handle:
            scripts[os.path.basename(path)] = handle.read()
    for path in sorted(glob.glob(os.path.join(HERE, "*.py"))):
        name = os.path.basename(path)
        if not (name.startswith("test") or name == "tests.py"):
            with open(path, encoding="utf-8") as handle:
                modules[name] = handle.read()
    return scripts, modules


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

    def test_each_window_step_s_refusal_says_what_it_writes(self):
        # #2120: every step that needs the window (sections.WINDOWED, and transients_time and proof5, which check it
        # themselves) refuses with a reason of its own, norns.WINDOW_WRITES', which says what that step writes or
        # replaces on the device; a step added to the set with no reason fails here, and so does a reason left for
        # a step no longer in it. The soak (not a step) has its own, and a set load gives its own at its call
        import section7
        needs = sections.WINDOWED | {"transients_time", "proof5"}
        self.assertEqual(set(norns.WINDOW_WRITES), needs | {"soak"})
        with patch.object(section7, "board_model", return_value="Raspberry Pi 4 Model B Rev 1.4"):
            for name in sorted(needs):
                with self.subTest(step=name), tempfile.TemporaryDirectory() as out:
                    rig = stand_in(out, None)
                    rig.status = lambda: {"slot_seconds": 16, "tier": "high"}
                    rig.this_run = lambda: {}
                    with self.assertRaises(norns.RigError) as caught:
                        sections.STEPS[name](rig)
                    self.assertTrue(str(caught.exception).startswith(
                        "%s %s: it runs only inside the rig's set-aside window" % (name, norns.WINDOW_WRITES[name])),
                        str(caught.exception))
        self.assertTrue(self.refused(lambda rig: sections.soak(rig, 1.0)).startswith(
            "soak %s:" % norns.WINDOW_WRITES["soak"]))

    def own_window_stand_in(self, out, listing_row, set_aside_answer):
        """A rig whose device lists `listing_row` (a kept folder, or None)
        and whose device.sh answers set-aside with `set_aside_answer`; every
        other use of the device raises Sent, and verdicts are recorded."""
        rig = rig_module.Rig("offline", out)
        rig.write_json_atomic("expected.json", {"commit": "0d3804bc", "set_aside": None})

        def ssh(command, check=True, **_):
            if command == norns.WINDOW_LISTING:
                return ("%s\n" % listing_row if listing_row else "") + "rig-window-listing 0\n"
            if command.startswith("test ! -e"):
                return (0, "")
            raise Sent(command)
        rig.device = Mock(ssh=Mock(side_effect=ssh), lua=Mock(side_effect=Sent("lua")),
                          sc=Mock(side_effect=Sent("sc")), lua_value=Mock(side_effect=Sent("lua_value")))
        rig.device_sh = Mock(return_value=set_aside_answer)
        rig.verdict = Mock()
        rig.log = Mock()
        return rig

    def test_a_step_that_opens_its_own_window_refuses_one_open_and_records_nothing(self):
        # round 1 of #2120's fix: a step that sets the player's folder aside itself (sections.OPENS_WINDOW) needs no
        # kept folder on the device; with one there (a window open) device.sh set-aside refuses, and that refusal is
        # the step's precondition, never a verdict on the device (#1389 FAILED, 17.9 FAILED). Each refuses first,
        # naming the kept folder and `step restore`, before device.sh runs; and a set-aside that still answers "a
        # kept folder exists already" (one made since the read) is refused the same way, recording nothing
        import section17
        import section8_load
        exists = (1, "device.sh: a kept folder exists already: dust/data/%s (restore it first)" % WINDOW)
        self.assertEqual(sections.OPENS_WINDOW, frozenset(("first_run", "backups_and_restore", "record_load")))
        with patch.object(section17, "drops", return_value={}), \
                patch.object(section17, "data_sums", return_value={}), \
                patch.object(section8_load, "data_folders",
                             return_value={"dust/data/strata": "1:2", "dust/data/" + WINDOW: "1:3"}):
            for name in sorted(sections.OPENS_WINDOW):
                for row, answer in (("%s 49:7:100.0" % WINDOW, exists), (None, exists)):
                    with self.subTest(step=name, listed=row), tempfile.TemporaryDirectory() as out:
                        if row is None and name == "record_load":
                            continue  # its own read of the data folders refuses a kept folder before set-aside
                        rig = self.own_window_stand_in(out, row, answer)
                        with contextlib.redirect_stdout(io.StringIO()), \
                                self.assertRaises(norns.RigError) as caught:
                            sections.STEPS[name](rig)
                        text = str(caught.exception)
                        self.assertIn(WINDOW, text)
                        self.assertIn("`step restore`", text)
                        rig.verdict.assert_not_called()
                        if row is not None:
                            rig.device_sh.assert_not_called()

    def test_restore_with_no_window_open_refuses_and_records_nothing(self):
        # round 1 of #2120's fix: `step restore` closes a window; with no kept folder on the device device.sh
        # restore answers "nothing was set aside", the step's precondition, never a 17.3 FAILED
        import section17
        with tempfile.TemporaryDirectory() as out:
            rig = self.own_window_stand_in(out, None, (1, "device.sh: nothing was set aside: no "
                                                          "dust/data/strata-kept-* folder"))
            with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(norns.RigError) as caught:
                section17.restore(rig)
            self.assertIn("no set-aside window is open", str(caught.exception))
            rig.verdict.assert_not_called()
            rig.device_sh.assert_not_called()

    # #2146: what device.sh prints when it stops for a cause that is not the behavior under test, each quoted from
    # tools/factory/device.sh (a test below holds every one to its text there): the connection, a listing or REPL it
    # could not read, a precondition of the tool; and what it prints when the behavior under test fails
    SET_ASIDE_STOPS = (  # each before set-aside asks sclang about the engine
        (1, "device.sh: could not list the kept folders on the device; nothing was set aside"),
        (1, "device.sh: could not ask the device whether dust/data/strata is there"),
        (1, "device.sh: no dust/data/strata to set aside"),
        (1, "device.sh: matron's REPL did not answer the clear within 10 s; nothing was touched"),
        (1, "device.sh: a script is still loaded after the clear (strata); nothing was touched"),
        (2, "usage: device.sh [host] <command> ..."),
    )
    ENGINE_STILL = ("the running script ended (norns.script.clear())\ndevice.sh: sclang answers that the engine is "
                    "still there after 10 questions a second apart (Crone.engine.isNil: false); nothing was touched")
    SET_ASIDE_ANSWERED = (  # each after sclang answered the engine question readably, no fallback line
        (1, "the running script ended (norns.script.clear())\nthe engine is freed, and no write of its is left in "
            "dust/data/strata\ndevice.sh: the connection dropped before dust/data/strata was renamed; nothing was set "
            "aside"),
        (1, "the running script ended (norns.script.clear())\nthe engine is freed, and no write of its is left in "
            "dust/data/strata\ndevice.sh: could not rename dust/data/strata to dust/data/strata-kept-2026-12-08; "
            "nothing was set aside"),
        (1, "the running script ended (norns.script.clear())\ndust/data/strata still holds an engine write's .part, "
            "left by a write cut short; nothing was touched.\nRemove each by hand, then run the command again:"),
        (1, "the running script ended (norns.script.clear())\ndevice.sh: could not look for an engine write's .part "
            "in dust/data/strata; nothing was touched"),
        (1, ENGINE_STILL),
    )
    ENGINE_UNREAD = ("the running script ended (norns.script.clear())\nsclang's answer about the engine could not be "
                     "read (received: \"\"); waiting 5 s instead\ndevice.sh: could not rename dust/data/strata to "
                     "dust/data/strata-kept-2026-12-08; nothing was set aside")
    RESTORE_STOPS = (
        (1, "device.sh: could not list the kept folders on the device; nothing was touched"),
        (1, "device.sh: matron's REPL did not answer the clear within 10 s; nothing was touched"),
        (1, "device.sh: could not list dust/data/strata; nothing was touched"),
        (1, "device.sh: more than one kept folder, so none was restored: dust/data/strata-kept-2026-12-06"),
        (1, "device.sh: restore stopped: the connection failed during the removal, so dust/data/strata may be as it "
            "was\ndust/data/strata-kept-2026-12-06 still holds the data set aside; run restore again."),
        (1, "device.sh: restore stopped: the connection dropped before dust/data/strata-kept-2026-12-06 was renamed "
            "back\ndust/data/strata-kept-2026-12-06 still holds the data set aside; run restore again."),
    )
    RESTORE_REFUSALS = (
        "dust/data/strata holds more than a first run writes, so nothing was removed and "
        "dust/data/strata-kept-2026-12-06 stays.\nIt holds:\n  scenes.data\n  scenes.data.bak.3\nNot a first run's:\n"
        "  scenes.data.bak.3",
        "device.sh: restore stopped: dust/data/strata still holds files that are not a first run's (written since "
        "the listing?):\n  scenes.data.bak.3\ndust/data/strata-kept-2026-12-06 still holds the data set aside; run "
        "restore again.",
        "device.sh: restore stopped: could not rename dust/data/strata-kept-2026-12-06 back to dust/data/strata (is "
        "there a dust/data/strata again?)\ndust/data/strata-kept-2026-12-06 still holds the data set aside; run "
        "restore again.",
    )

    def test_the_stand_ins_quote_device_sh_and_the_markers_are_its_own(self):
        # #2146: the causes are told apart by lines device.sh already prints (it exits 1 for every one of them);
        # each stand-in answer above and each marker the rig reads is held to tools/factory/device.sh's text
        import judge
        with open(os.path.join(HERE, "..", "..", "tools", "factory", "device.sh"), encoding="utf-8") as handle:
            source = handle.read()
        for marker in (judge.RESTORE_REFUSES_FOLDER + judge.SET_ASIDE_ENGINE_ANSWERED
                       + (judge.SET_ASIDE_ENGINE_UNREAD, judge.ENGINE_STILL_THERE)):
            self.assertIn(marker, source)
        self.assertIn(judge.ENGINE_STILL_THERE, judge.SET_ASIDE_ENGINE_ANSWERED)
        quoted = [text for _, text in self.SET_ASIDE_STOPS + self.SET_ASIDE_ANSWERED + self.RESTORE_STOPS] + list(
            self.RESTORE_REFUSALS)
        for text in quoted + [self.ENGINE_UNREAD]:
            for line in text.splitlines():
                line = line.removeprefix("device.sh: ").removeprefix("restore stopped: ").strip()
                words = re.split(r"dust/data/strata-kept-\d{4}-\d{2}-\d{2}|dust/data/strata\b|10 s|5 s|\(received: \"\"\)|"
                                 r"scenes\.data(?:\.bak\.3)?$|usage: device\.sh.*|10 questions|\(strata\)", line)
                for word in words:
                    word = word.strip(" :")
                    if len(word) > 12:
                        with self.subTest(line=line):
                            self.assertIn(word, source)

    def test_a_set_aside_that_stops_short_refuses_and_records_nothing(self):
        # #2146: first_run and backups_and_restore turned any non-zero device.sh set-aside into 17.9 or #1389
        # FAILED; one that stops for the connection, a listing or REPL it could not read, or a precondition of the
        # tool never ran the check: the step refuses with device.sh's words and records no verdict
        # (backups_and_restore: whatever stopped it, as no set-aside line is #1385's or #1389's); a first_run
        # stopped before set-aside asked sclang about the engine leaves 17.9 to the next set-aside, still the first
        import section17
        with patch.object(section17, "drops", return_value={}), \
                patch.object(section17, "data_sums", return_value={}):
            for name in ("first_run", "backups_and_restore"):
                answers = self.SET_ASIDE_STOPS + (self.SET_ASIDE_ANSWERED if name == "backups_and_restore" else ())
                for answer in answers:
                    with self.subTest(step=name, answer=answer), tempfile.TemporaryDirectory() as out:
                        rig = self.own_window_stand_in(out, None, answer)
                        with contextlib.redirect_stdout(io.StringIO()), \
                                self.assertRaises(norns.RigError) as caught:
                            sections.STEPS[name](rig)
                        self.assertIn(answer[1].splitlines()[-1][-120:], str(caught.exception))
                        self.assertIn("no verdict", str(caught.exception))
                        rig.verdict.assert_not_called()
                        if name == "first_run":  # the next set-aside is still the first: it judges 17.9
                            rig.device_sh.return_value = self.SET_ASIDE_ANSWERED[0]
                            rig.verdict.side_effect = lambda item, verdict, *a, **k: rig.write_json_atomic(
                                "verdicts.json", {item: {"verdict": verdict}})
                            with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(norns.RigError):
                                sections.STEPS[name](rig)
                            self.assertEqual(rig.verdict.call_args[0][:2], ("17.9", "PASSED"))

    def test_a_first_set_aside_that_answered_then_stopped_passes_17_9_before_it_refuses(self):
        # #2146 (second follow-up): 17.9 is judged from the session's first set-aside whenever it got past sclang's
        # answer about the engine with no fallback line (it printed what set-aside prints only after that answer):
        # PASSED, recorded before the step refuses for what stopped it after; at a later set-aside, nothing
        import section17
        with patch.object(section17, "drops", return_value={}), \
                patch.object(section17, "data_sums", return_value={}):
            for answer in self.SET_ASIDE_ANSWERED:
                for recorded in (False, True):
                    with self.subTest(answer=answer, recorded=recorded), tempfile.TemporaryDirectory() as out:
                        rig = self.own_window_stand_in(out, None, answer)
                        if recorded:
                            rig.write_json_atomic("verdicts.json", {"17.9": {"verdict": "PASSED"}})
                        with contextlib.redirect_stdout(io.StringIO()), \
                                self.assertRaises(norns.RigError) as caught:
                            section17.first_run(rig)
                        self.assertIn("17.1", str(caught.exception))
                        if recorded:
                            rig.verdict.assert_not_called()
                        else:
                            rig.verdict.assert_called_once()
                            self.assertEqual(rig.verdict.call_args[0][:2], ("17.9", "PASSED"))
                            self.assertIn(answer[1].splitlines()[-1][-60:], rig.verdict.call_args[0][2])

    def test_the_engine_still_there_is_named_a_suspected_fault_in_strata(self):
        # #2146 (second follow-up, ruled): "sclang answers that the engine is still there" is neither the
        # connection nor the tool: the engine still running after the script was cleared, a suspected fault in
        # Strata that no item of the checklist judges; each step it stops says so in plain words, quoting the line
        import section17
        still = self.ENGINE_STILL.splitlines()[-1].removeprefix("device.sh: ")
        with patch.object(section17, "drops", return_value={}), \
                patch.object(section17, "data_sums", return_value={}), \
                patch.object(rig_module, "settle_kept_files", lambda rig: None), \
                patch.object(section17, "scene_names", return_value=[]):
            for name, listed in (("first_run", None), ("backups_and_restore", None),
                                 ("restore", "%s 49:7:100.0" % WINDOW)):
                with self.subTest(step=name), tempfile.TemporaryDirectory() as out:
                    rig = self.own_window_stand_in(out, listed, (1, self.ENGINE_STILL))
                    rig.save_json("17", "data-sums-set-aside", {"kept": {}, "window": WINDOW, "window_id": "49:7:100.0"})
                    with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(norns.RigError) as caught:
                        sections.STEPS[name](rig)
                    text = str(caught.exception)
                    for words in ("not the connection or the tool", "still running after the script was cleared",
                                  "suspected fault in Strata", still):
                        self.assertIn(words, text)
                    if name != "first_run":  # first_run records 17.9 PASSED: the answer was read
                        rig.verdict.assert_not_called()

    def window_restore_stand_in(self, out, kept_by_first_run):
        """A rig whose device lists WINDOW as 49:7:100.0, whose device.sh
        restore succeeds, with no kept folder after it; first_run's record of
        its window (or none) saved as `kept_by_first_run`."""
        rig = self.own_window_stand_in(out, "%s 49:7:100.0" % WINDOW, (0, "the running script ended\ndust/data/%s "
                                                                          "renamed back to dust/data/strata" % WINDOW))
        if kept_by_first_run is not None:
            rig.save_json("17", "data-sums-set-aside", dict({"before": {"a": "1"}, "kept": {"a": "1"}},
                                                            **kept_by_first_run))
        listing = rig.device.ssh.side_effect

        def ssh(command, check=True, **kwargs):
            if command.startswith("find dust/data -maxdepth 1"):
                return ""
            return listing(command, check=check, **kwargs)
        rig.device.ssh.side_effect = ssh
        rig.load_script = Mock()
        return rig

    def test_first_run_records_its_window_s_identity_for_restore(self):
        # #2146 (second follow-up): first_run records the name and identity of the window it opened beside its
        # checksums, read from the device after set-aside, which is what `step restore` compares
        import section17
        with tempfile.TemporaryDirectory() as out:
            rig = self.own_window_stand_in(out, None, (0, "the engine is freed, and no write of its is left in "
                                                          "dust/data/strata\ndust/data/strata set aside as dust/data/"
                                                          "%s; run restore before the session ends" % WINDOW))
            listing = rig.device.ssh.side_effect

            def ssh(command, check=True, **kwargs):
                if command == norns.WINDOW_LISTING and rig.device_sh.called:
                    return "%s 49:7:100.0\nrig-window-listing 0\n" % WINDOW
                return listing(command, check=check, **kwargs)
            rig.device.ssh.side_effect = ssh
            rig.listen = Mock(side_effect=Sent("listen"))  # stop right after the record is saved
            with patch.object(section17, "drops", return_value={}), \
                    patch.object(section17, "data_sums", return_value={}), \
                    contextlib.redirect_stdout(io.StringIO()), self.assertRaises(Sent):
                section17.first_run(rig)
            saved = rig.read_json("17/data-sums-set-aside.json", {})
            self.assertEqual((saved.get("window"), saved.get("window_id")), (WINDOW, "49:7:100.0"))

    def simulated_session(self, out):
        """A rig over a simulated device: device.sh set-aside opens a window
        (a new identity each time), restore closes it, the listing and the
        kept folders' find answer from that state. state["unreadable"] reads
        of the listing answer garbage first (open_window_identity refuses),
        state["fail_restore"] restores stop short first, and
        state["find_raises"] makes the kept folders' find raise."""
        state = {"window": None, "opened": 0, "unreadable": 0, "unreadable_after_set_aside": 0,
                 "fail_restore": 0, "find_raises": False}
        rig = rig_module.Rig("offline", out)
        rig.write_json_atomic("expected.json", {"commit": "0d3804bc", "set_aside": None})

        def ssh(command, check=True, **_):
            if command == norns.WINDOW_LISTING:
                if state["unreadable"]:
                    state["unreadable"] -= 1
                    return "garbage"
                return ("%s %s\n" % state["window"] if state["window"] else "") + "rig-window-listing 0\n"
            if command.startswith("find dust/data -maxdepth 1"):
                if state["find_raises"]:
                    raise norns.RigError("directory unavailable")
                return "dust/data/%s\n" % state["window"][0] if state["window"] else ""
            if command.startswith("test ! -e"):
                return (0, "")
            raise Sent(command)

        def device_sh(command, *arguments, **_):
            if command == "set-aside":
                state["opened"] += 1
                state["window"] = (WINDOW, "49:%d:100.0" % state["opened"])
                state["unreadable"] += state["unreadable_after_set_aside"]
                state["unreadable_after_set_aside"] = 0
                return 0, ("the engine is freed, and no write of its is left in dust/data/strata\ndust/data/strata set "
                           "aside as dust/data/%s; run restore before the session ends" % WINDOW)
            if command == "restore":
                if state["fail_restore"]:
                    state["fail_restore"] -= 1
                    return 1, "device.sh: could not list dust/data/strata; nothing was touched"
                state["window"] = None
                return 0, "dust/data/%s renamed back to dust/data/strata" % WINDOW
            raise Sent(command)

        def verdict(item, verdict, *args, **kwargs):
            verdicts = rig.read_json("verdicts.json", {}) or {}
            verdicts[item] = {"verdict": verdict}
            rig.write_json_atomic("verdicts.json", verdicts)
        rig.device = Mock(ssh=Mock(side_effect=ssh), lua=Mock(side_effect=Sent("lua")),
                          sc=Mock(side_effect=Sent("sc")), lua_value=Mock(side_effect=Sent("lua_value")))
        rig.device_sh = Mock(side_effect=device_sh)
        rig.verdict = Mock(side_effect=verdict)
        rig.log = Mock()
        rig.load_script = Mock()
        rig.status = Mock(return_value={"first_run": "none"})
        rig.listen = Mock(side_effect=Sent("listen"))  # first_run stops once its window and record are in place
        return rig, state

    @contextlib.contextmanager
    def session_patches(self):
        import section17
        with patch.object(section17, "drops", return_value={}), \
                patch.object(section17, "data_sums", return_value={"a": "1"}), \
                patch.object(section17, "scene_names", return_value=[]), \
                patch.object(section17.time, "sleep", lambda seconds: None), \
                patch.object(rig_module, "settle_kept_files", lambda rig: None):
            yield

    def follow_way_out(self, rig, text):
        """Run the steps a message's "Way out:" names, in order (first_run
        stops at its listen, its window and record in place); returns the
        17.3 verdicts recorded on the way."""
        way = re.search(r"Way out[^:]*: (.*?)(?:\.(?:\s|$)|$)", text)
        self.assertIsNotNone(way, text)
        steps = re.findall(r"`step (\w+)`", way.group(1))
        self.assertTrue(steps, text)
        rig.verdict.reset_mock()
        for name in steps:
            try:
                with contextlib.redirect_stdout(io.StringIO()):
                    sections.STEPS[name](rig)
            except Sent:
                self.assertEqual(name, "first_run")
        return [c for c in rig.verdict.call_args_list if c[0][0] == "17.3"]

    def test_first_run_s_unread_identity_names_a_way_out_that_gives_a_17_3(self):
        # #2146 (third follow-up): a first_run that could not read its window's identity names the way out, and
        # following it records a 17.3 (the first restore closes that window with none)
        with tempfile.TemporaryDirectory() as out, self.session_patches():
            rig, state = self.simulated_session(out)
            state["unreadable_after_set_aside"] = 1
            with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(Sent):
                sections.STEPS["first_run"](rig)
            line = next(c[0][0] for c in rig.log.call_args_list if "identity could not be read" in c[0][0])
            judged = self.follow_way_out(rig, line)
            self.assertEqual(len(judged), 1, line)
            self.assertIsNone(state["window"])

    def test_restore_on_another_window_names_a_way_out_that_gives_a_17_3(self):
        # #2146 (third follow-up): restore closing a window first_run did not open names the way out to a 17.3,
        # whether its restore succeeded or stopped short; following each records a 17.3
        for fail in (0, 1):
            with self.subTest(restore_stops_first=bool(fail)), tempfile.TemporaryDirectory() as out, \
                    self.session_patches():
                rig, state = self.simulated_session(out)
                rig.save_json("17", "data-sums-set-aside", {"kept": {}, "window": WINDOW, "window_id": "49:9:100.0"})
                state["window"], state["fail_restore"] = (WINDOW, "49:5:100.0"), fail
                printed = io.StringIO()
                if fail:
                    with contextlib.redirect_stdout(printed), self.assertRaises(norns.RigError) as caught:
                        sections.STEPS["restore"](rig)
                    text = str(caught.exception)
                else:
                    with contextlib.redirect_stdout(printed):
                        self.assertEqual(sections.STEPS["restore"](rig), 0)
                    text = printed.getvalue()
                rig.verdict.assert_not_called()
                self.assertEqual(len(self.follow_way_out(rig, text)), 1, text)

    def test_restore_reads_an_unreadable_listing_again_and_refuses_before_restoring(self):
        # #2146 (third follow-up): an unreadable listing at restore is read again (bounded): once unreadable, the
        # clean restore of first_run's window still judges 17.3; unreadable at every try, restore refuses before
        # device.sh restore runs, the window left open and no verdict, and its way out records the 17.3
        import section17
        for unreadable, judged_now in ((1, True), (section17.WINDOW_READ_TRIES, False)):
            with self.subTest(unreadable=unreadable), tempfile.TemporaryDirectory() as out, self.session_patches():
                rig, state = self.simulated_session(out)
                with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(Sent):
                    sections.STEPS["first_run"](rig)
                rig.verdict.reset_mock()
                state["unreadable"] = unreadable
                if judged_now:
                    with contextlib.redirect_stdout(io.StringIO()):
                        self.assertEqual(section17.restore(rig), 0)
                    self.assertEqual(rig.verdict.call_args[0][0], "17.3")
                    continue
                with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(norns.RigError) as caught:
                    section17.restore(rig)
                rig.verdict.assert_not_called()
                self.assertNotIn(unittest.mock.call("restore", timeout=unittest.mock.ANY),
                                 rig.device_sh.call_args_list)
                self.assertIsNotNone(state["window"])  # left open
                self.assertEqual(len(self.follow_way_out(rig, str(caught.exception))), 1)

    def test_a_successful_restore_never_leaves_expected_json_naming_the_window(self):
        # #2146 (third follow-up): after device.sh restore succeeds the window is closed (it exits 0 only once
        # the kept folder is renamed back); a kept-folders read that raises never leaves expected.json naming it,
        # on another window's restore and on first_run's
        import section17
        for ours in (False, True):
            with self.subTest(first_runs_window=ours), tempfile.TemporaryDirectory() as out, self.session_patches():
                rig, state = self.simulated_session(out)
                if ours:
                    with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(Sent):
                        sections.STEPS["first_run"](rig)
                else:
                    state["window"] = (WINDOW, "49:5:100.0")
                    rig.set_aside_window(WINDOW)
                self.assertEqual(rig.read_json("expected.json", {}).get("set_aside"), WINDOW)
                state["find_raises"] = True
                with contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(section17.restore(rig), 0)
                self.assertIsNone(rig.read_json("expected.json", {}).get("set_aside"))

    def backups_stand_in(self, out, restore_answer, kept_read, sums_after):
        """backups_and_restore's rig: set-aside opens WINDOW, the trials and
        loads stand in, `restore_answer` is device.sh restore's, and the
        kept folders' read and the restored checksums answer `kept_read` and
        `sums_after` (an exception raises)."""
        rig = self.own_window_stand_in(out, None, (0, "the engine is freed, and no write of its is left in dust/data/"
                                                      "strata\ndust/data/strata set aside as dust/data/%s; run restore "
                                                      "before the session ends" % WINDOW))
        listing = rig.device.ssh.side_effect

        def ssh(command, check=True, **kwargs):
            if command.startswith("ls -A "):
                return "scenes.data\n"
            if command.startswith("ls -d dust/data/strata-kept-*"):
                if isinstance(kept_read, Exception):
                    raise kept_read
                return kept_read
            return listing(command, check=check, **kwargs)
        rig.device.ssh.side_effect = ssh
        rig.listen, rig.load_script, rig.quiet = Mock(return_value=["L10/matron.txt"]), Mock(), Mock()
        rig.status = Mock(return_value={"first_run": "recalled"})
        sums = iter([{"scenes.data": "1"}, sums_after])

        def data_sums(rig, folder=None):
            value = next(sums)
            if isinstance(value, Exception):
                raise value
            return value
        return rig, data_sums, restore_answer

    def test_backups_and_restore_survives_its_reads_after_the_restore_failing(self):
        # #2146 (fourth follow-up): backups_and_restore's reads after device.sh restore (the kept folders, the
        # restored checksums) were unguarded: one raising after a successful restore lost #1385 and #1389 and left
        # expected.json naming the closed window. Each is guarded: both verdicts are recorded from what the step
        # holds, #1389 NOT YET where it needs the read (never FAILED on a read that failed), and expected.json no
        # longer names the window once device.sh restore succeeded (it still does after a restore that stopped)
        import judge
        import landing10
        import section17
        lost = norns.RigError("connection lost")
        cases = (("kept read raises", (0, "renamed back"), lost, {"scenes.data": "1"}, None),
                 ("checksums raise", (0, "renamed back"), "", lost, None),
                 ("restore stopped, kept read raises", (1, "device.sh: could not list dust/data/strata; nothing was "
                                                           "touched"), lost, {"scenes.data": "1"}, WINDOW))
        for label, answer, kept_read, sums_after, window_after in cases:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as out:
                rig, data_sums, restore_answer = self.backups_stand_in(out, answer, kept_read, sums_after)
                with patch.object(landing10, "gave_way_trial", return_value={"trial": 1}), \
                        patch.object(landing10.judge, "backups_gave_way", return_value=("PASSED", "trials")), \
                        patch.object(section17, "load_set", lambda rig, key: None), \
                        patch.object(section17, "data_sums", data_sums), \
                        patch.object(landing10.time, "sleep", lambda seconds: None), \
                        patch.object(rig_module, "restore_window", return_value=restore_answer), \
                        contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(landing10.backups_and_restore(rig), 0)
                verdicts = {c[0][0]: c[0][1] for c in rig.verdict.call_args_list}
                self.assertEqual(verdicts.get("#1385"), "PASSED")
                self.assertEqual(verdicts.get("#1389"), judge.NOT_YET, rig.verdict.call_args_list)
                self.assertEqual(rig.read_json("expected.json", {}).get("set_aside"), window_after)

    def run_backups(self, rig, data_sums, restore_answer, trial=None):
        """backups_and_restore on its stand-in; `trial` replaces gave_way_trial."""
        import landing10
        import section17
        restore = (Mock(side_effect=restore_answer) if isinstance(restore_answer, BaseException)
                   else Mock(return_value=restore_answer))
        with patch.object(landing10, "gave_way_trial", trial or Mock(return_value={"trial": 1})), \
                patch.object(landing10.judge, "backups_gave_way", return_value=("PASSED", "trials")), \
                patch.object(section17, "load_set", lambda rig, key: None), \
                patch.object(section17, "data_sums", data_sums), \
                patch.object(landing10.time, "sleep", lambda seconds: None), \
                patch.object(rig_module, "restore_window", restore), \
                contextlib.redirect_stdout(io.StringIO()):
            result = landing10.backups_and_restore(rig)
        return result, restore

    def test_backups_and_restore_s_listing_before_the_restore_failing_still_restores(self):
        # #2146 (fifth follow-up): the data folder's listing before the restore (`ls -A`) was unguarded: raising,
        # it skipped the restore (the window left open), lost the completed trials' #1385 and replaced any error
        # of the step's body. Guarded, the restore runs and #1385 is recorded from the trials; the listing, which
        # no verdict reads, is saved unread (None) and logged; an error of the body is the one raised
        lost = norns.RigError("ls -A failed")
        with tempfile.TemporaryDirectory() as out:
            rig, data_sums, answer = self.backups_stand_in(out, (0, "renamed back"), "", {"scenes.data": "1"})
            listing = rig.device.ssh.side_effect

            def ssh(command, check=True, **kwargs):
                if command.startswith("ls -A "):
                    raise lost
                return listing(command, check=check, **kwargs)
            rig.device.ssh.side_effect = ssh
            result, restore = self.run_backups(rig, data_sums, answer)
            self.assertEqual(result, 0)
            restore.assert_called_once()
            verdicts = {c[0][0]: c[0][1] for c in rig.verdict.call_args_list}
            self.assertEqual(verdicts.get("#1385"), "PASSED")
            self.assertIn("#1389", verdicts)
            self.assertIsNone(rig.read_json("L10/backups.json", {}).get("listing_before_restore", "missing"))
            self.assertIsNone(rig.read_json("expected.json", {}).get("set_aside"))
            self.assertTrue(any("ls -A failed" in c[0][0] for c in rig.log.call_args_list))
        with tempfile.TemporaryDirectory() as out:  # the body's own error is the one raised
            rig, data_sums, answer = self.backups_stand_in(out, (0, "renamed back"), "", {"scenes.data": "1"})
            rig.device.ssh.side_effect = ssh
            with self.assertRaisesRegex(ValueError, "the trial broke"):
                self.run_backups(rig, data_sums, answer, trial=Mock(side_effect=ValueError("the trial broke")))
            rig.verdict.assert_not_called()

    def test_backups_and_restore_s_restore_that_does_not_finish_is_a_stopped_restore(self):
        # #2146 (sixth follow-up): restore_window in backups_and_restore's finally raised unguarded when device.sh
        # timed out or could not start (TimeoutExpired, OSError from device_sh): it replaced any error of the
        # body, lost the completed trials' #1385 and skipped #1389. Caught as a stopped restore (no exit status,
        # the error as its text): #1385 recorded, #1389 NOT YET (never FAILED on the kept folder still there),
        # expected.json left naming the window, the way out (`step restore`) said; an error of the body is raised
        import subprocess
        import judge
        for error in (subprocess.TimeoutExpired(["device.sh", "restore"], 300), OSError("device.sh cannot start")):
            with self.subTest(error=type(error).__name__), tempfile.TemporaryDirectory() as out:
                rig, data_sums, _ = self.backups_stand_in(out, None, "dust/data/%s\n" % WINDOW, {"scenes.data": "2"})
                printed = io.StringIO()
                with contextlib.redirect_stdout(printed):
                    result, restore = self.run_backups(rig, data_sums, error)
                self.assertEqual(result, 0)
                verdicts = {c[0][0]: c[0][1:3] for c in rig.verdict.call_args_list}
                self.assertEqual(verdicts.get("#1385", (None,))[0], "PASSED")
                self.assertEqual(verdicts.get("#1389", (None,))[0], judge.NOT_YET, verdicts)
                self.assertIn("`step restore`", verdicts["#1389"][1])
                self.assertEqual(rig.read_json("expected.json", {}).get("set_aside"), WINDOW)
                said = printed.getvalue() + " ".join(c[0][0] for c in rig.log.call_args_list)
                self.assertIn("`step restore`", said)
                self.assertIn(type(error).__name__, said)
            with tempfile.TemporaryDirectory() as out:  # the body's own error is the one raised
                rig, data_sums, _ = self.backups_stand_in(out, None, "dust/data/%s\n" % WINDOW, {"scenes.data": "1"})
                with self.assertRaisesRegex(ValueError, "the trial broke"):
                    self.run_backups(rig, data_sums, error, trial=Mock(side_effect=ValueError("the trial broke")))
        with tempfile.TemporaryDirectory() as out:  # no kept folder left after it: observed closed, so cleared
            rig, data_sums, _ = self.backups_stand_in(out, None, "", {"scenes.data": "1"})
            with contextlib.redirect_stdout(io.StringIO()):
                self.run_backups(rig, data_sums, OSError("device.sh cannot start"))
            self.assertIsNone(rig.read_json("expected.json", {}).get("set_aside"))
            said = " ".join(c[0][0] for c in rig.log.call_args_list)
            self.assertIn("the window is closed", said)
            self.assertNotIn("Way out: `step restore`", said)
        # the judge: a restore with no exit status is a stopped restore, NOT YET whatever the folder shows
        judged = judge.restore_after_sets({"status": None, "text": "device.sh restore did not finish",
                                           "kept_left": [WINDOW], "sums_before": {"a": "1"},
                                           "sums_restored": {"a": "2"}})
        self.assertEqual(judged[0], judge.NOT_YET, judged[1])

    def test_backups_and_restore_s_kept_checksums_failing_restores_and_records_nothing(self):
        # #2146 (fifth follow-up, pinned as it is): the kept folder's checksums (inside the step's try, before any
        # trial) raising: the finally restores, the window is closed and expected.json cleared, no verdict is
        # recorded (no trial ran), and the read's own error is raised
        with tempfile.TemporaryDirectory() as out:
            rig, _, answer = self.backups_stand_in(out, (0, "renamed back"), "", {"scenes.data": "1"})
            sums = iter([norns.RigError("kept sums failed"), {"scenes.data": "1"}])

            def data_sums(rig, folder=None):
                value = next(sums)
                if isinstance(value, Exception):
                    raise value
                return value
            with self.assertRaisesRegex(norns.RigError, "kept sums failed"):
                self.run_backups(rig, data_sums, answer)
            rig.verdict.assert_not_called()
            self.assertIsNone(rig.read_json("expected.json", {}).get("set_aside"))

    def test_first_run_s_kept_checksums_failing_leaves_the_window_open_and_named(self):
        # #2146 (fifth follow-up, pinned as it is): first_run's checksums of the kept folder raising after a
        # successful set-aside: 17.9 is already recorded, the window stays open and named in expected.json, no
        # checksums file is written, the read's error is raised; `step restore` then closes the window with no
        # 17.3 and the closed window's way out, which followed records a 17.3
        import section17
        with tempfile.TemporaryDirectory() as out, self.session_patches():
            rig, state = self.simulated_session(out)

            def data_sums(rig, folder=None):
                if folder is not None:
                    raise norns.RigError("kept sums failed")
                return {"a": "1"}
            with patch.object(section17, "data_sums", data_sums), contextlib.redirect_stdout(io.StringIO()), \
                    self.assertRaisesRegex(norns.RigError, "kept sums failed"):
                section17.first_run(rig)
            self.assertEqual([c[0][:2] for c in rig.verdict.call_args_list], [("17.9", "PASSED")])
            self.assertEqual(rig.read_json("expected.json", {}).get("set_aside"), WINDOW)
            self.assertIsNotNone(state["window"])
            self.assertIsNone(rig.read_json("17/data-sums-set-aside.json", None))
            rig.verdict.reset_mock()
            printed = io.StringIO()
            with contextlib.redirect_stdout(printed):
                self.assertEqual(section17.restore(rig), 0)
            rig.verdict.assert_not_called()
            self.assertIn("`step first_run` recorded no window", printed.getvalue())
            self.assertEqual(len(self.follow_way_out(rig, printed.getvalue())), 1)

    def test_record_load_s_restore_survives_its_read_after_the_restore_failing(self):
        # #2146 (fourth follow-up): record_load's restore_original read the data folders again after device.sh
        # restore; that read raising after a successful restore made the step "restoration pending", leaving
        # expected.json naming the closed window and skipping the scratch folder's return and 8.1/8.2. After a
        # successful restore it is closed whatever the read says; after one that stopped, still pending
        import section8_load
        identity = {"original_data_id": "1:2", "original_scratch_id": "absent"}
        for status, pending in ((0, False), (1, True)):
            with self.subTest(restore_status=status), tempfile.TemporaryDirectory() as out:
                rig = self.own_window_stand_in(out, None, (0, ""))
                rig.set_aside_window(WINDOW)
                rig.load_script = Mock()
                scratch = Mock()
                with patch.object(section8_load, "owned_data",
                                  side_effect=[WINDOW, norns.RigError("connection lost")]), \
                        patch.object(rig_module, "restore_window", return_value=(status, "restore answer")), \
                        patch.object(section8_load, "restore_scratch", scratch):
                    if pending:
                        with self.assertRaises(norns.RigError):
                            section8_load.restore_original(rig, "8/record-load-x", identity, True)
                        self.assertEqual(rig.read_json("expected.json", {}).get("set_aside"), WINDOW)
                    else:
                        section8_load.restore_original(rig, "8/record-load-x", identity, True)
                        self.assertIsNone(rig.read_json("expected.json", {}).get("set_aside"))
                        scratch.assert_called_once()
                        rig.load_script.assert_called_once()

    def test_restore_judges_17_3_only_for_the_window_first_run_opened(self):
        # #2146 (second follow-up): #1389's NOT YET sends the operator to `step restore` to close a window
        # backups_and_restore opened; restore judges 17.3 only for the window first_run opened (its name and
        # identity, recorded with first_run's checksums), never against another window's or over the session's
        # 17.3: another window, one first_run recorded no identity for, or none recorded, is closed with no verdict
        import judge
        import section17
        ours = {"window": WINDOW, "window_id": "49:7:100.0"}
        cases = (("first_run's", ours, True), ("another of the same name", dict(ours, window_id="49:9:300.0"), False),
                 ("no identity recorded", {"window": WINDOW}, False), ("no first_run record", None, False))
        for label, kept, judged in cases:
            with self.subTest(case=label), tempfile.TemporaryDirectory() as out:
                rig = self.window_restore_stand_in(out, kept)
                rig.write_json_atomic("expected.json", {"commit": "0d3804bc", "set_aside": WINDOW})
                with patch.object(rig_module, "settle_kept_files", lambda rig: None), \
                        patch.object(section17, "scene_names", return_value=[]), \
                        patch.object(section17, "data_sums", return_value={"a": "1"}), \
                        patch.object(section17.time, "sleep", lambda seconds: None), \
                        patch.object(rig, "status", return_value={"first_run": "none"}, create=True), \
                        contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(section17.restore(rig), 0)
                rig.device_sh.assert_called_once()  # the window is closed either way
                self.assertIsNone(rig.read_json("expected.json", {}).get("set_aside"))
                if judged:
                    self.assertEqual(rig.verdict.call_args[0][0], "17.3")
                else:
                    rig.verdict.assert_not_called()
                    self.assertIsNone(rig.read_json("17/restore.json", None))
        self.assertIn("`step restore`", judge.restore_after_sets({"status": 1, "text": "device.sh: could not list "
                                                                  "dust/data/strata; nothing was touched"})[1])

    def test_a_set_aside_that_could_not_read_sclang_still_fails_17_9_at_the_first(self):
        # #2146: 17.9 is the first set-aside's own line about sclang's answer; a set-aside that printed the fallback
        # line shows 17.9 failing whatever stopped it after: FAILED at the session's first set-aside; at a later one
        # (17.9 recorded) and in backups_and_restore (no set-aside line is #1389's behavior) a refusal, no verdict
        import section17
        with patch.object(section17, "drops", return_value={}), \
                patch.object(section17, "data_sums", return_value={}):
            with tempfile.TemporaryDirectory() as out:
                rig = self.own_window_stand_in(out, None, (1, self.ENGINE_UNREAD))
                with contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(section17.first_run(rig), 1)
                rig.verdict.assert_called_once()
                item, verdict, what = rig.verdict.call_args[0][:3]
                self.assertEqual((item, verdict), ("17.9", "FAILED"))
                self.assertIn("sclang's answer about the engine could not be read", what)
            for name, recorded in (("first_run", True), ("backups_and_restore", False)):
                with self.subTest(step=name), tempfile.TemporaryDirectory() as out:
                    rig = self.own_window_stand_in(out, None, (1, self.ENGINE_UNREAD))
                    if recorded:
                        rig.write_json_atomic("verdicts.json", {"17.9": {"verdict": "PASSED"}})
                    with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(norns.RigError):
                        sections.STEPS[name](rig)
                    rig.verdict.assert_not_called()

    def test_a_restore_that_stops_short_refuses_17_3_and_leaves_1389_not_yet(self):
        # #2146: device.sh restore that stops before it judges the folder (the connection, a listing or REPL it
        # could not read, a precondition of the tool) never ran 17.3's or #1389's check: `step restore` refuses
        # with device.sh's words and records no 17.3; #1389 reads NOT YET. Its own refusals of the folder (what
        # 17.3 and #1389 judge) still record FAILED
        import judge
        import section17
        for answer in self.RESTORE_STOPS + tuple((1, text) for text in self.RESTORE_REFUSALS):
            refused = answer[1] in self.RESTORE_REFUSALS
            with self.subTest(answer=answer), tempfile.TemporaryDirectory() as out:
                rig = self.own_window_stand_in(out, "%s 49:7:100.0" % WINDOW, answer)
                rig.save_json("17", "data-sums-set-aside", {"kept": {}, "window": WINDOW, "window_id": "49:7:100.0"})
                with patch.object(rig_module, "settle_kept_files", lambda rig: None), \
                        patch.object(section17, "scene_names", return_value=[]), \
                        contextlib.redirect_stdout(io.StringIO()):
                    if refused:
                        self.assertEqual(section17.restore(rig), 1)
                        self.assertEqual(rig.verdict.call_args[0][:2], ("17.3", "FAILED"))
                    else:
                        with self.assertRaises(norns.RigError) as caught:
                            section17.restore(rig)
                        self.assertIn(answer[1].splitlines()[0][-100:], str(caught.exception))
                        self.assertIn("no 17.3 verdict", str(caught.exception))
                        rig.verdict.assert_not_called()
                judged = judge.restore_after_sets({"status": 1, "text": answer[1], "kept_left": [WINDOW],
                                                   "sums_before": {"a": "1"}, "sums_restored": {}})
                self.assertEqual(judged[0], judge.FAILED if refused else judge.NOT_YET, judged[1])
                if not refused:
                    self.assertIn(answer[1].splitlines()[0][-100:], judged[1])

    def test_transients_time_checks_the_window_before_it_reads_the_device(self):
        # round 1 of #2120's fix: with no window open, transients_time refuses before its status and board reads
        import section12
        import section7
        with tempfile.TemporaryDirectory() as out:
            rig = stand_in(out, None)
            with patch.object(section7, "board_model", side_effect=Sent("board_model")):
                with self.assertRaises(norns.RigError) as caught:
                    section12.transients_time(rig)
            self.assertTrue(str(caught.exception).startswith("transients_time "), str(caught.exception))

    def test_an_unreadable_tier_file_refuses_the_tier_steps_naming_it(self):
        # round 1 of #2121's fix: tier-original.json is read before the window check; a corrupt or unreadable one
        # is refused, named and said unreadable, with or without a window open, and nothing is written
        import section7
        for window in (None, WINDOW):
            for name, call in (("tier", lambda rig: section7.tier(rig)),
                               ("tier", lambda rig: section7.tier(rig, "standard", 16)),
                               ("proof6", section7.proof)):
                with self.subTest(window=window, step=name, call=call), tempfile.TemporaryDirectory() as out:
                    rig = rig_module.Rig("offline", out)
                    rig.write_json_atomic("expected.json", {"commit": "0d3804bc", "set_aside": window})
                    rig.write_json_atomic("tier-original.json", {"performance": "high", "buffer_seconds": 120})
                    os.truncate(os.path.join(out, "tier-original.json"), 10)  # cut short: no longer JSON
                    with open(os.path.join(out, "tier-original.json"), "rb") as handle:
                        corrupt = handle.read()

                    def ssh(command, **_):
                        if command.startswith("test -d"):
                            return ""
                        if command == norns.WINDOW_LISTING:
                            return "%s 49:7:100.0\nrig-window-listing 0\n" % WINDOW
                        raise Sent(command)
                    rig.device = Mock(ssh=Mock(side_effect=ssh), lua=Mock(side_effect=Sent("lua")),
                                      lua_value=Mock(side_effect=Sent("lua_value")))
                    rig.log = Mock()
                    with patch.object(section7, "board_model", side_effect=Sent("board_model")), \
                            self.assertRaises(norns.RigError) as caught:
                        call(rig)
                    text = str(caught.exception)
                    self.assertIn("tier-original.json in %s could not be read" % out, text)
                    rig.device.lua.assert_not_called()
                    with open(os.path.join(out, "tier-original.json"), "rb") as handle:
                        self.assertEqual(handle.read(), corrupt)

    def test_the_tier_steps_refusal_names_what_they_write(self):
        # #2120: `step tier` and `step proof6` write Strata's performance.data (in the window's first-run folder),
        # never a set or a slot: their refusal says so, not the set loads' and slot writes' reason
        import section7
        for name, call in (("tier", lambda rig: section7.tier(rig)),
                           ("tier", lambda rig: section7.tier(rig, "standard", 16)),
                           ("proof6", section7.proof)):
            with self.subTest(step=name, call=call):
                text = self.refused(call)
                self.assertTrue(text.startswith(name + " writes Strata's performance.data"), text)
                self.assertNotIn("factory set", text)
                self.assertNotIn("buffer slot", text)
                self.assertIn("set-aside window", text)
                self.assertIn("never the player's", text)
                self.assertIn("`step first_run`", text)

    def test_the_soak_and_the_set_load_refuse_with_no_window_open(self):
        import section17
        import section1391
        for name, call in (("soak", lambda rig: sections.soak(rig, 1.0)),
                           ("set load", lambda rig: section17.load_set(rig, "tide")),
                           ("set load", lambda rig: section1391.factory_workload(rig, "cuts"))):
            with self.subTest(call=name):
                self.assertIn("set-aside window", self.refused(call))

    def test_the_steps_that_check_the_window_themselves_refuse_with_none_open(self):
        import section12
        import section7
        import technique5
        with patch.object(section7, "board_model", return_value="Raspberry Pi 4 Model B Rev 1.4"):
            for name, call in (("transients_time", section12.transients_time), ("proof5", technique5.proof)):
                for window in (None, True, "../strata"):
                    with self.subTest(step=name, window=window), tempfile.TemporaryDirectory() as out:
                        rig = stand_in(out, window)
                        rig.status = lambda: {"slot_seconds": 16, "tier": "high"}
                        rig.this_run = lambda: {}
                        with self.assertRaises(norns.RigError) as caught:
                            call(rig)
                        self.assertIn("set-aside window", str(caught.exception))
                        self.assertIn(name, str(caught.exception))

    def test_the_forced_tier_and_its_put_back_stay_in_one_window(self):
        # #2049: Strata's performance.data is written only in a window's first-run folder, and tier-original.json
        # goes back only into the window it was kept in; the player's file is never written
        import rig as rig_module
        import section7
        player = {"performance": "high", "buffer_seconds": 120}
        for order in ("forced, restored, put back", "forced, reopened the same day, put back",
                      "forced with the player's folder", "legacy original"):
            with self.subTest(order=order), tempfile.TemporaryDirectory() as out:
                rig = rig_module.Rig("offline", out)
                state = {"window": WINDOW, "identity": "49:7:100.0", "folders": {"player": dict(player)}}
                state["folders"][state["identity"]] = {"performance": "auto", "buffer_seconds": 60}
                sent = []

                def live():
                    return state["folders"][state["identity"] if state["window"] else "player"]

                def ssh(command, **_):
                    sent.append(command)
                    if command.startswith("test -d"):
                        return ""
                    if command == norns.WINDOW_LISTING:
                        return ("%s %s\n" % (state["window"], state["identity"]) if state["window"] else "") + \
                            "rig-window-listing 0\n"
                    raise AssertionError(command)

                def lua(text, **_):
                    sent.append(text)
                    if "rig-setting" in text:
                        return "rig-setting %(performance)s %(buffer_seconds)d" % live()
                    choice = re.search(r'set_setting\("performance", "(\w+)"\).*set_setting\("buffer_seconds", (\d+)\)',
                                       text)
                    live().update(performance=choice.group(1), buffer_seconds=int(choice.group(2)))
                    return "rig-set true true"
                rig.device = Mock(ssh=Mock(side_effect=ssh), lua=Mock(side_effect=lua))
                rig.load_script = Mock()
                rig.status = Mock(return_value={"tier": "standard", "slot_seconds": 16})
                rig.log = Mock()

                def window(name, identity=None):
                    state.update(window=name, identity=identity)
                    if name:
                        state["folders"].setdefault(identity, {"performance": "auto", "buffer_seconds": 60})
                    rig.write_json_atomic("expected.json", {"commit": "0d3804bc", "set_aside": name})
                window(WINDOW, "49:7:100.0")
                if order == "forced with the player's folder":
                    window(None)
                    with self.assertRaises(norns.RigError) as caught:
                        section7.tier(rig, "standard", 16)
                    self.assertIn("set-aside window", str(caught.exception))
                    self.assertFalse(any("set_setting" in c for c in sent), sent)
                    self.assertEqual(state["folders"]["player"], player)
                    continue
                if order == "legacy original":
                    # kept by a rig before #2049 (no window): perhaps the player's own, so never replaced or applied
                    rig.write_json_atomic("tier-original.json", {"performance": "high", "buffer_seconds": 120})
                    for call in (lambda: section7.tier(rig, "standard", 16), lambda: section7.tier(rig)):
                        with self.assertRaises(norns.RigError) as caught:
                            call()
                        self.assertIn("records no window", str(caught.exception))
                    self.assertEqual(rig.read_json(section7.ORIGINAL, None), {"performance": "high", "buffer_seconds": 120})
                    self.assertFalse(any("set_setting" in c for c in sent), sent)
                    continue
                section7.tier(rig, "standard", 16)
                kept = rig.read_json(section7.ORIGINAL, None)
                self.assertEqual((kept["performance"], kept["window"], kept["window_id"]),
                                 ("auto", WINDOW, "49:7:100.0"))
                self.assertEqual(state["folders"]["player"], player)
                if order == "forced, restored, put back":
                    window(None)
                else:
                    window(WINDOW, "49:7:200.0")  # the same day's name, another window
                del sent[:]
                with self.assertRaises(norns.RigError) as caught:
                    section7.tier(rig)
                self.assertFalse(any("set_setting" in c for c in sent), sent)
                self.assertEqual(state["folders"]["player"], player)
                self.assertEqual(rig.read_json(section7.ORIGINAL, None), kept)
                if order == "forced, reopened the same day, put back":
                    self.assertIn("not the one open now", str(caught.exception))
                    # forcing again in the new window keeps the old one aside and records this window's own
                    section7.tier(rig, "standard", 16)
                    self.assertEqual(rig.read_json(section7.ORIGINAL, None)["window_id"], "49:7:200.0")
                    self.assertTrue(any(name.startswith("tier-original-") for name in os.listdir(out)), os.listdir(out))
                    section7.tier(rig)
                    self.assertEqual(state["folders"]["49:7:200.0"], {"performance": "auto", "buffer_seconds": 60})
                    self.assertIsNone(rig.read_json(section7.ORIGINAL, None))
                self.assertEqual(state["folders"]["player"], player)

    def test_a_legacy_tier_file_is_named_with_its_by_hand_line_when_no_window_is_open(self):
        # #2121: a tier-original.json a rig before #2049 kept (no window) may mean the player's own tier is still
        # forced; the steps that would put it back or force it refuse with no window open, and that refusal gives
        # the file's by-hand line (legacy_original_text), so the operator need not open a window to read it. Nothing
        # reaches the device: the refusal and the line come from the output folder alone
        import section7
        legacy = {"performance": "high", "buffer_seconds": 120}
        for window in (None, "../strata"):
            for name, call in (("tier", lambda rig: section7.tier(rig)),
                               ("tier", lambda rig: section7.tier(rig, "standard", 16)),
                               ("proof6", section7.proof)):
                with self.subTest(window=window, step=name, call=call), tempfile.TemporaryDirectory() as out:
                    rig = rig_module.Rig("offline", out)
                    rig.write_json_atomic("expected.json", {"commit": "0d3804bc", "set_aside": window})
                    rig.write_json_atomic("tier-original.json", legacy)
                    rig.device = Mock(ssh=Mock(side_effect=Sent("ssh")), lua=Mock(side_effect=Sent("lua")),
                                      sc=Mock(side_effect=Sent("sc")))
                    rig.log = Mock()
                    with contextlib.redirect_stdout(io.StringIO()), self.assertRaises(norns.RigError) as caught:
                        call(rig)
                    text = str(caught.exception)
                    self.assertTrue(text.startswith(name + " writes Strata's performance.data"), text)
                    self.assertIn(section7.legacy_original_text(rig, legacy), text)
                    self.assertIn("tier-original.json in %s records no window" % out, text)
                    self.assertIn("move the file aside", text)
                    self.assertEqual(rig.device.mock_calls, [])
                    self.assertEqual(rig.read_json(section7.ORIGINAL, None), legacy)
                    self.assertEqual(sorted(os.listdir(out)), ["expected.json", section7.ORIGINAL])

    def test_a_legacy_tier_file_stops_the_tier_steps_before_anything_long_or_written_in_a_window(self):
        # #2121: with a window open, a legacy tier-original.json refuses `step proof6` before its board, status and
        # setting reads, its benchmark, its CPU limit and windows and anything it writes, and `step tier` before
        # any Lua is sent: only the window's own reads (`test -d` and the listing) may reach the device first
        import section7
        legacy = {"performance": "high", "buffer_seconds": 120}
        long_or_written = ("board_model", "benchmark_s", "limit_cpus", "cpus_limited", "window", "setting")
        for name, call in (("tier", lambda rig: section7.tier(rig)),
                           ("tier", lambda rig: section7.tier(rig, "standard", 16)),
                           ("proof6", section7.proof)):
            with self.subTest(step=name, call=call), tempfile.TemporaryDirectory() as out:
                rig = rig_module.Rig("offline", out)
                rig.write_json_atomic("expected.json", {"commit": "0d3804bc", "set_aside": WINDOW})
                rig.write_json_atomic("tier-original.json", legacy)
                sent = []

                def ssh(command, **_):
                    sent.append(command)
                    if command.startswith("test -d") or command == norns.WINDOW_LISTING:
                        return "" if command.startswith("test -d") else \
                            "%s 49:7:100.0\nrig-window-listing 0\n" % WINDOW
                    raise Sent(command)
                rig.device = Mock(ssh=Mock(side_effect=ssh), lua=Mock(side_effect=Sent("lua")),
                                  lua_value=Mock(side_effect=Sent("lua_value")), sc=Mock(side_effect=Sent("sc")))
                rig.status = Mock(side_effect=Sent("status"))
                rig.log = Mock()
                with contextlib.ExitStack() as stack:
                    stubs = {f: stack.enter_context(patch.object(section7, f, side_effect=Sent(f)))
                             for f in long_or_written}
                    stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
                    with self.assertRaises(norns.RigError) as caught:
                        call(rig)
                self.assertIn("tier-original.json in %s records no window" % out, str(caught.exception))
                for function, stub in stubs.items():
                    stub.assert_not_called()
                rig.status.assert_not_called()
                self.assertEqual([c for c in sent if not (c.startswith("test -d") or c == norns.WINDOW_LISTING)], [])
                for method in ("lua", "lua_value", "sc"):
                    getattr(rig.device, method).assert_not_called()
                self.assertEqual(rig.read_json("tier-original.json", None), legacy)

    def test_a_legacy_tier_file_s_line_says_where_it_was_kept_only_on_conclusive_evidence(self):
        # #2049, rounds 2 to 4: a tier-original.json a rig before #2049 kept records no window. "Set SETUP back"
        # writes the file over the player's tier and "remove it" lost the player's only record of it (the line now
        # says to move it aside, never to delete it), so each is given only when the file's time is corroborated:
        # dated within LEGACY_KEPT_WITHIN_S of the start-up checks logged last before it, and before its run's own
        # `tier forced` line. The old force_tier kept the file, then set, loaded and only then logged `tier forced`,
        # so a refusal or a kill leaves no line: each row of the report's table is a case here, in the old code's
        # order, with the file's time moved later (touch, an editor, a copy) and earlier
        import section7
        import startup
        other = "strata-kept-2026-11-30"
        base = time.mktime((2026, 12, 1, 9, 0, 0, 0, 0, -1))
        legacy = {"performance": "auto", "buffer_seconds": 60}

        def C(window, failed=False, dated=True, name=None, at=None):  # one run's preflight start-up checks
            return ("checks", window, failed, dated, name, at)
        F = ("forced",)  # `tier forced`, logged only after set_setting, load_script and status
        R = ("refused",)  # set_setting refused: the run's error, no `tier forced`
        K = ("keep",)  # tier-original.json written (force_tier with no file yet)

        def T(at=None):  # the file's time moved (touch, an editor, a copy): to this event's time, or to `at`
            return ("touch", at)

        def W(seconds):  # the next event comes this many seconds after the last (60 by default)
            return ("wait", seconds)

        def P(setting):  # proof6's `technique 6 proof` line, logged after its `tier forced`, with the setting found
            return ("proof", setting)
        cases = {
            "the reviewer's (round 3): forced and put back with no window, then kept in a window and refused":
                ([C(None), F, C(None), F, C(WINDOW), K, R, C(WINDOW)], "unknown"),
            "kept with no window and refused": ([C(None), K, R], "unknown"),
            "kept with no window, killed after the set or the load": ([C(None), K], "unknown"),
            "kept and forced with no window": ([C(None), K, F], "outside"),
            "kept and forced in a window": ([C(WINDOW), K, F], "inside"),
            "kept in a window, killed, the log ending before the file": ([C(None), F, C(WINDOW), K], "unknown"),
            "kept with no window, then forced in a window over it": ([C(None), K, F, C(WINDOW), F], "unknown"),
            "kept with no window, then a window run with no force": ([C(None), K, F, C(WINDOW)], "unknown"),
            "kept with no window, then a failed check after the last line": ([C(None), K, F, C(None, failed=True)],
                                                                              "unknown"),
            "kept in a window and refused, then forced with no window": ([C(WINDOW), K, R, C(None), F], "unknown"),
            "kept and forced in a window, then forced with no window": ([C(WINDOW), K, F, C(None), F], "warned"),
            "the put-back killed before its remove": ([C(None), K, F, C(None), F], "unknown"),
            "a put-back that removed it, then a keep in a window": ([C(None), F, C(None), F, C(other), K, F],
                                                                    "inside"),
            "the file older than every check": ([K, C(None), F], "unknown"),
            "its own checks' evidence gone": ([C(None), C(WINDOW, dated=False), K, F], "unknown"),
            "the next checks' evidence gone": ([C(None), K, C(WINDOW, dated=False)], "unknown"),
            "a window run's evidence gone, kept and forced in it": ([C(None), C(WINDOW, dated=False), K, F], "unknown"),
            "a run with no window, its evidence gone, kept and forced in it": ([C(WINDOW), C(None, dated=False), K, F],
                                                                               "unknown"),
            "a failed check before it": ([C(WINDOW, failed=True), K, F], "unknown"),
            "one evidence file named by two entries": ([C(None, name="startup-1.txt"), K, F,
                                                        C(WINDOW, name="startup-1.txt")], "unknown"),
            "the checks' times out of order": ([C(None, at=900), C(WINDOW), K, F], "unknown"),
            "no rig.log": ([K], "unknown"),
            # copied without its times (cp -r): every file's time is the copy's, in copy order; the truth here is
            # "inside" (warned), and dated by the copy the checks with no window, whose run forced, would come last
            # before the file
            "the folder copied without its times": ([C(WINDOW), K, F, C(None), F], "unknown"),
            "its time unread": ([C(None), K, F], "unread"),
            # round 4: the file's time is corroborated, not trusted alone
            "the reviewer's (round 4): kept and forced in a window, closed by device.sh restore, a run with no "
            "window, then the file touched": ([C(WINDOW), K, F, C(None), T()], "unknown"),
            "the same, the window closed by step restore": ([C(WINDOW), K, F, C(WINDOW), C(None), T()], "unknown"),
            "the same, the window never closed": ([C(WINDOW), K, F, C(WINDOW), T()], "unknown"),
            "touched 30 s into a run with no window and no force": ([C(WINDOW), K, F, C(None), W(30), T()],
                                                                    "unknown"),
            "touched just after a run with no window forced over it": ([C(WINDOW), K, F, C(None), F, W(10), T()],
                                                                       "unknown"),
            "kept at the bound after its checks": ([C(None), W(section7.LEGACY_KEPT_WITHIN_S), K, F], "outside"),
            "kept later than the bound after its checks": ([C(None), W(section7.LEGACY_KEPT_WITHIN_S + 1), K, F],
                                                           "unknown"),
            "moved earlier than every check (touch -d, a backup's time)": ([C(None), K, F, T(at=50)], "unknown"),
            "moved earlier into another run, its checks the old file's": ([C(None), F, C(None), F, C(WINDOW), K, F,
                                                                         T(at=70)], "unknown"),
            "proof6's setting found as kept": ([C(None), K, F, P(legacy)], "outside"),
            "proof6's setting found other than the file": ([C(None), K, F,
                                                            P({"performance": "high", "buffer_seconds": 120})],
                                                           "unknown"),
            "the checks before midnight, the file and its line after": ([W(15 * 3600 - 60), C(None), W(90), K, F],
                                                                       "outside"),
        }
        for case, (events, expected) in cases.items():
            with self.subTest(case=case), tempfile.TemporaryDirectory() as out:
                rig = rig_module.Rig("offline", out)
                rig.write_json_atomic("expected.json", {"commit": "0d3804bc", "set_aside": WINDOW})
                clock, step = 0, 60
                real_strftime = time.strftime
                original = os.path.join(out, "tier-original.json")

                def log_at(text, at):  # rig.log's time of day, as the run would have written it
                    with patch.object(rig_module.time, "strftime",
                                      lambda form, when=None: real_strftime(form, time.localtime(at))):
                        rig.log(text)
                with contextlib.redirect_stdout(io.StringIO()):
                    for event in events:
                        if event[0] == "wait":
                            step = event[1]
                            continue
                        clock, step = clock + step, 60
                        if event[0] == "checks":
                            _, window, failed, dated, name, at = event
                            at = clock if at is None else at  # its own time; the next events go on from the clock
                            lines = ["dust/data/" + window] if window else ["dust/data/strata"]
                            ok, detail, advice = startup.kept_check(lines, window)
                            name = name or "startup-%06d.txt" % clock
                            path = os.path.join(out, "startup", name)
                            if dated and not os.path.exists(path):
                                path = rig.write_evidence("startup", name, "checks\n")
                                os.utime(path, (base + at, base + at))
                            log_at("start-up checks (%s):\n%s" % (path, startup.format_checks([{
                                "ok": ok and not failed, "detail": detail, "advice": advice,
                                "name": "no kept data folder but the rig's own open window (the data is not left "
                                        "set aside)"}])), base + at)  # as Rig.check
                        elif event[0] == "forced":
                            log_at("tier forced: setting standard 16 s, running standard with 16 s slots",
                                   base + clock)
                        elif event[0] == "refused":
                            log_at("the setting standard 16 was refused: 'rig-set false'", base + clock)
                        elif event[0] == "proof":
                            log_at("technique 6 proof: %s" % json.dumps({"as_found": {
                                "setting": event[1], "tier": "high", "slot_seconds": 60}, "proved": True}),
                                base + clock)
                        elif event[0] == "touch":
                            moved = base + (event[1] if event[1] is not None else clock)
                            os.utime(original, (moved, moved))
                        elif not os.path.exists(original):  # once: the old force_tier never rewrote it
                            rig.write_json_atomic("tier-original.json", legacy)
                            os.utime(original, (base + clock, base + clock))
                if case == "the folder copied without its times":
                    copied = base + 86400 * 3
                    for offset, name in ((1, "startup/startup-000060.txt"), (3, "tier-original.json"),
                                         (2, "startup/startup-000240.txt")):
                        os.utime(os.path.join(out, name), (copied + offset, copied + offset))
                if case == "no rig.log":
                    self.assertFalse(os.path.exists(rig.log_path))
                sent = []

                def ssh(command, **_):
                    sent.append(command)
                    if command.startswith("test -d"):
                        return ""
                    if command == norns.WINDOW_LISTING:
                        return "%s 49:7:100.0\nrig-window-listing 0\n" % WINDOW
                    raise AssertionError(command)
                rig.device = Mock(ssh=Mock(side_effect=ssh), lua=Mock(side_effect=Sent("lua")))
                unread = patch.object(section7, "legacy_kept_time", return_value=None) if expected == "unread" \
                    else contextlib.nullcontext()
                with unread, contextlib.redirect_stdout(io.StringIO()):
                    for call in (lambda: section7.tier(rig), lambda: section7.tier(rig, "standard", 16)):
                        with self.assertRaises(norns.RigError) as caught:
                            call()
                        text = str(caught.exception)
                        self.assertIn("records no window", text)
                        self.assertIn("rig.log lines read:", text)
                        self.assertNotIn("remove the file", text)  # never deleted: the record is kept aside
                        # a file kept with no window open holds what SETUP had then, which an earlier run may have
                        # forced: no text says outright that it holds the player's own setting
                        self.assertNotIn("holds the player's own setting", text)
                        if expected in ("inside", "warned", "outside"):
                            # it quotes the checks it read (their time, text, date and kept-folder line), the gap
                            # it measured and its run's `tier forced` line
                            self.assertRegex(text, r"\d\d:\d\d:\d\d start-up checks \(.*\): \[dated 2026-12-0[12]")
                            self.assertRegex(text, r"kept \d+ s after those checks \(at most %d s\)"
                                             % section7.LEGACY_KEPT_WITHIN_S)
                            self.assertRegex(text, r"its run's `tier forced` line logged \d+ s after it")
                            self.assertRegex(text, r"\d\d:\d\d:\d\d tier forced: setting standard 16 s")
                        if expected in ("inside", "warned"):
                            self.assertIn("set nothing in SETUP", text)
                            self.assertIn("move the file aside", text)
                            self.assertNotIn("set them back", text)
                            self.assertIn(other if "put-back" in case else WINDOW, text)
                            self.assertIn("set aside by the rig's first run", text)
                            self.assertEqual("forced with no window open after it was kept" in text,
                                             expected == "warned", text)
                        elif expected == "outside":
                            self.assertIn("set them back", text)
                            self.assertNotIn("set nothing in SETUP", text)
                            self.assertIn("kept by a run with no window open, so it holds what SETUP had when that "
                                          "run began", text)
                            self.assertIn("the player's own setting unless an earlier run had already changed it, "
                                          "and the rig cannot tell which", text)
                        else:
                            # the rig cannot tell: both cases, how to tell them apart, nothing written unless shown
                            self.assertIn("cannot tell", text)
                            self.assertIn("set aside by the rig's first run", text)
                            self.assertIn("write nothing over it", text)
                            self.assertIn("keep the file", text)
                            self.assertIn("move the file aside", text)
                            self.assertIn("set them back", text)
                self.assertEqual(rig.read_json("tier-original.json", None), legacy)
                self.assertFalse(any("set_setting" in c for c in sent), sent)

    def test_a_window_listing_that_does_not_parse_is_never_taken_as_a_window(self):
        # round 2 (cannot be verified offline): whatever the device's find prints, an answer that is not the
        # listing's rows and its exit status 0 is never a match and never a window's identity: each step refuses,
        # quoting it, before anything is kept, set or put back
        import section7
        bad = {"an empty answer": "",
               "an error line": "bash: find: command not found\n",
               "a find without -printf": "find: unrecognized: -printf\nrig-window-listing 1\n",
               "a name with no identity": WINDOW + "\nrig-window-listing 0\n",
               "an identity cut short": WINDOW + " 49:7\nrig-window-listing 0\n",
               "a row after the status": "rig-window-listing 0\n" + WINDOW + " 49:7:100.0\n",
               "a failed listing with a row": WINDOW + " 49:7:100.0\nrig-window-listing 1\n"}
        good = {"no window": ("rig-window-listing 0\n", (None, None)),
                "a window": (WINDOW + " 49:7:100.0\nrig-window-listing 0\n", (WINDOW, "49:7:100.0"))}

        def stand(answer, out):
            rig = rig_module.Rig("offline", out)
            rig.write_json_atomic("expected.json", {"commit": "0d3804bc", "set_aside": WINDOW})

            def ssh(command, **_):
                if command == norns.WINDOW_LISTING:
                    return answer
                if command.startswith("test -d"):
                    return ""
                raise Sent(command)
            rig.device = Mock(ssh=Mock(side_effect=ssh), lua=Mock(side_effect=Sent("lua")))
            rig.log = Mock()
            return rig
        for case, (answer, expected) in good.items():
            with self.subTest(case=case), tempfile.TemporaryDirectory() as out:
                rig = stand(answer, out)
                self.assertEqual(norns.open_window_identity(rig), expected)
                # the identity read is logged, for the first run on a device to show
                self.assertTrue(any(expected[1] is None or expected[1] in str(c) for c in rig.log.call_args_list),
                                rig.log.call_args_list)
        record = {"window": WINDOW, "window_id": "49:7:100.0", "token": "a" * 32}
        for case, answer in bad.items():
            with self.subTest(case=case), tempfile.TemporaryDirectory() as out:
                rig = stand(answer, out)
                with patch.object(norns, "file_transaction", side_effect=lambda rig, action, **_: (
                        None if action == "inspect" else Sent(action))) as transaction:
                    for name, call in (("identity", lambda: norns.open_window_identity(rig)),
                                       ("same window", lambda: norns.kept_here(rig, record)),
                                       ("keep_files", lambda: norns.keep_files(rig, [("dust/data/strata", "x")])),
                                       ("force_tier", lambda: section7.tier(rig, "standard", 16)),
                                       ("put back", lambda: section7.tier(rig))):
                        with self.assertRaises(norns.RigError, msg=name) as caught:
                            call()
                        self.assertIn("cannot read the set-aside window", str(caught.exception), name)
                        self.assertIn(repr(answer.strip()[-200:]), str(caught.exception), name)
                    self.assertEqual([c.args[1] for c in transaction.call_args_list if c.args[1] != "inspect"], [])
                rig.device.lua.assert_not_called()
                self.assertFalse(os.path.exists(os.path.join(out, "tier-original.json")))

    def test_file_start_refuses_an_occupied_slot_before_keeping_or_loading_anything(self):
        import judge
        import section8
        rig = Mock()
        rig.this_run.return_value = {}
        rig.device.lua_value.return_value = "8"
        occupied = dict.fromkeys(section8.SLOT_FIELDS, 0)
        occupied["frames"] = 96000
        with patch.object(section8, "capacity", return_value={"lua_seconds": 300, "server_rate": 48000}), \
                patch.object(judge, "high_slot_capacity", return_value=(judge.PASSED, "")), \
                patch.object(section8, "read_slot", lambda rig, slot, state: state.update(occupied)), \
                patch.object(norns, "keep_files", side_effect=Sent("keep_files")) as keep:
            section8.file_start(rig)
        out = rig.save_json.call_args.args[2]
        self.assertIn("occupied", out["measurement_error"])
        keep.assert_not_called()
        rig.device.ssh.assert_not_called()

    def test_record_timing_refuses_a_slot_8_that_is_not_empty_before_keeping_anything(self):
        import section7
        import section8_timing
        rig = Mock(engine_broken=None)
        rig.this_run.return_value = {"commit": "0d3804bc", "date": "2026-12-07"}
        rig.device.ssh.return_value = "1000000a"
        rig.device.lua_value.side_effect = lambda expression, **_: (
            "internal" if "clock_source" in expression else "false loaded 2")
        with patch.object(section7, "board_model", return_value="Raspberry Pi 4 Model B Rev 1.4"), \
                patch.object(section8_timing, "judgments"), \
                patch.object(norns, "keep_files", side_effect=Sent("keep_files")) as keep:
            with self.assertRaises(norns.RigError) as caught:
                section8_timing.record_timing(rig, "sync")
        self.assertIn("slot 8 must be empty", str(caught.exception))
        keep.assert_not_called()

    def test_the_sliced_link_fixture_waits_for_an_empty_slot_before_keeping_anything(self):
        import section12
        import sliced_link_fixture as fixture
        order = []

        def loaded(rig, slot):
            order.append(("wait_empty", slot))
            raise norns.RigError("not empty")
        with patch.object(fixture, "recover"), patch.object(fixture, "confirmed_source", return_value=None), \
                patch.object(fixture, "matron_restored", return_value=False), \
                patch.object(norns, "file_transaction", return_value=None), \
                patch.object(section12, "wait_empty", side_effect=loaded), \
                patch.object(norns, "keep_files", side_effect=lambda *a: order.append("keep_files")):
            with self.assertRaisesRegex(norns.RigError, "not empty"):
                fixture.Fixture(Mock(), "a" * 32).__enter__()
        self.assertEqual(order, [("wait_empty", fixture.SLOT)])
        # and the wait refuses a slot that stays loaded
        rig = Mock()
        rig.device.sc_value.return_value = "-1"
        clock = iter(range(0, 100, 5))
        with patch.object(section12.time, "monotonic", lambda: next(clock)), patch.object(section12.time, "sleep"):
            with self.assertRaisesRegex(norns.RigError, "empty slot"):
                section12.wait_empty(rig, fixture.SLOT)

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
        found = sweep_sources(*rig_sources())
        self.assertIn("driver.lua rig.file_offset", found)
        self.assertIn("sliced_link_render.py render", found)
        for constant in ("section12.py SETUP", "section12.py PUT_BACK", "section3.py TURNS_DURING_SAVE",
                         "section8_timing.py SYNC_ARM", "section8_timing.py sync_capture"):
            self.assertIn(constant, found)  # module-level texts and what sends them (#1792 round 2)
        self.assertEqual(sorted(found - set(DATA_WRITERS)), [], "classify each new writer in DATA_WRITERS")
        self.assertEqual(sorted(set(DATA_WRITERS) - found), [], "a writer listed that no longer writes")

    def test_each_hand_listed_writer_is_a_real_function_the_sweep_cannot_see(self):
        # #2046, round 2: each entry a real top-level function the sweep does not find, with the path it writes, why
        # the player's data is safe, and a stand-in test of its guard that exists
        found = sweep_sources(*rig_sources())
        self.assertTrue(HAND_WRITERS)
        for entry in sorted(HAND_WRITERS):
            with self.subTest(writer=entry):
                self.assertEqual(hand_writer_problems(entry, HAND_WRITERS[entry], found), [])

    def test_a_hand_listed_writer_missing_any_part_is_refused(self):
        # each requirement fails on its own when broken
        found = sweep_sources(*rig_sources())
        entry = sorted(HAND_WRITERS)[0]
        good = dict(HAND_WRITERS[entry]) if isinstance(HAND_WRITERS[entry], dict) else {}
        broken = {
            "a function that does not exist": ("link_clock.py no_such_function", good, "no top-level function"),
            "a file that does not exist": ("no_such_file.py marker_takes", good, "no file"),
            "one the sweep finds": ("section8_timing.py sync_capture", good, "DATA_WRITERS"),
            "no path it writes": (entry, dict(good, writes=""), "no writes"),
            "no reason": (entry, dict(good, reason="  "), "no reason"),
            "no stand-in test": (entry, dict(good, test=""), "no test"),
            "a stand-in test that does not exist": (entry, dict(good, test="test_no_such_guard"), "no test"),
            "a plain string, as before": (entry, "an empty slot 8 only", "not a record"),
        }
        for case, (name, record, said) in broken.items():
            with self.subTest(case=case):
                problems = hand_writer_problems(name, record, found)
                self.assertTrue(any(said in problem for problem in problems), problems)
        self.assertEqual(hand_writer_problems(entry, good, found), [], "the good record itself")

    def test_link_clock_s_takes_refuse_a_slot_8_that_is_not_empty(self):
        # #2046: the guard that keeps `link_clock record` off a slot 8 holding the player's audio
        import link_clock
        for state in ("false loaded 16.0", "true empty 0", "false empty 4.5", "unread"):
            with self.subTest(state=state):
                rig = Mock()
                rig.device.lua_value.side_effect = lambda expression: "true" if "play_state" in expression else state
                with patch.object(norns, "keep_files", side_effect=Sent("keep_files")) as keep, \
                        patch.object(link_clock.timing, "sync_capture", side_effect=Sent("take")) as take:
                    with self.assertRaises(norns.RigError) as caught:
                        link_clock.marker_takes(rig, {}, "12/link")
                    self.assertIn("slot 8 must be empty", str(caught.exception))
                    keep.assert_not_called()
                    take.assert_not_called()
                with patch.object(link_clock, "link_binary", return_value="linkhut"), \
                        patch.object(link_clock, "read", side_effect=Sent("read")) as read:
                    with self.assertRaises(norns.RigError) as caught:
                        link_clock.run_clock(rig, "record")
                    self.assertIn("slot 8 must be empty", str(caught.exception))
                    read.assert_not_called()
        # an empty slot goes on past each guard: to the backup, and to the clock's first read
        rig = Mock()
        rig.device.lua_value.side_effect = lambda expression: "true" if "play_state" in expression else "false empty 0"
        with patch.object(norns, "keep_files", side_effect=Sent("keep_files")), self.assertRaises(Sent):
            link_clock.marker_takes(rig, {}, "12/link")
        with patch.object(link_clock, "link_binary", return_value="linkhut"), \
                patch.object(link_clock, "read", side_effect=Sent("read")), self.assertRaises(Sent):
            link_clock.run_clock(rig, "record")

    def test_the_load_steps_probe_s_labels_name_every_step_that_sends_it(self):
        # #2043: section1388.probe_text (which reads load-steps.scd) is sent by each step that calls it, and each
        # checks the window itself; the labels name them all
        with open(os.path.join(HERE, "section1388.py"), encoding="utf-8") as handle:
            tree = ast.parse(handle.read())
        senders = set()
        for function in tree.body:
            if not isinstance(function, ast.FunctionDef):
                continue
            calls = [node for node in ast.walk(function) if isinstance(node, ast.Call)]
            if any(isinstance(c.func, ast.Name) and c.func.id == "probe_text" for c in calls):
                for call in calls:
                    if isinstance(call.func, ast.Attribute) and call.func.attr == "require_window":
                        senders.add(call.args[1].value)
        self.assertEqual(senders, {"load_steps", "load_steps_proof"})
        for entry in ("load-steps.scd (chunk)", "section1388.py probe_text"):
            for step in senders:
                self.assertRegex(DATA_WRITERS[entry], r"\b%s\b" % step, entry)
                self.assertIn(step, sections.WINDOWED)

    def test_a_planted_writer_in_a_module_constant_or_an_sclang_string_is_found(self):
        """The next writer cannot slip past in Python: a module-level Lua
        text, and an sclang engine command inside a function (#1792 round 2)."""
        lua = ('ARM = \'params:set("record_sync", 1); record_buffer(8)\'\n\n\n'
               'def arm(rig):\n    rig.device.lua(ARM)\n')
        self.assertEqual(sweep_sources({}, {"plant.py": lua}), {"plant.py ARM", "plant.py arm"})
        elsewhere = "import plant\n\n\ndef go(rig):\n    rig.device.lua(plant.ARM % 8)\n"
        self.assertIn("other.py go", sweep_sources({}, {"plant.py": lua, "other.py": elsewhere}))
        sc = ("def load(rig):\n"
              "    rig.device.sc('NetAddr.localAddr.sendMsg(\"/command/loadBuffer\", 7, ~path, 0)')\n")
        self.assertEqual(sweep_sources({}, {"plant.py": sc}), {"plant.py load"})
        self.assertEqual(sweep_sources({}, {"plant.py": "def quiet(rig):\n    rig.device.sc('postln(1)')\n"}), set())

    def test_a_planted_direct_engine_write_is_found(self):
        """An engine method called in sent text, not through its command
        (load-steps.scd's e.loadSlot), is a write too (#1792 round 3)."""
        sent = "def go(rig):\n    rig.device.sc('Crone.engine.loadSlot(7, ~path, 0)')\n"
        self.assertEqual(sweep_sources({}, {"plant.py": sent}), {"plant.py go"})
        self.assertEqual(sweep_sources({"plant.scd": "~e.clearSlot(7);\n"}, {}), {"plant.scd (chunk)"})
        self.assertEqual(sweep_sources({"plant.lua": "engine.clearBuffer(7)\n"}, {}), {"plant.lua (chunk)"})
        self.assertIn("load-steps.scd (chunk)", sweep_sources(*rig_sources()))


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
                    patch.object(norns, "require_no_window", lambda rig, what: None), \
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

    def test_an_older_trace_s_entry_refuses_the_trace_and_stays_for_the_by_hand_fix(self):
        """#1797 review: an entry with no OSCdef (a bare function, an older
        rig's) cannot tell a wrapper from an original: nothing is wrapped."""
        import section1391
        import trace1391
        rig, sent, body = Mock(), [], Mock()

        def sc(text, **_):
            sent.append(text)
            return "rig-trace refused: an older trace" if text == trace1391.SC_TRACE_ON else ""
        rig.device.sc.side_effect = sc
        with patch.object(section1391, "gate_settings", return_value={"window": 85}), \
                patch.object(section1391, "restore_gate_settings") as restore:
            with self.assertRaises(norns.RigError) as caught:
                trace1391.with_trace(rig, body)
        self.assertIn("~rigTraceWrapped = nil", str(caught.exception))
        body.assert_not_called()
        restore.assert_called_once()
        self.assertEqual(sent, [trace1391.SC_TRACE_ON])  # nothing installed, so nothing taken out
        rig.device.ssh.assert_called_once()  # the sampler still removed
        on = trace1391.SC_TRACE_ON
        self.assertLess(on.index("rig-trace refused"), on.index("prFunc_"))
        self.assertIn("~rigTraceWrapped[key].isArray", trace1391.SC_TRACE_OFF)


if __name__ == "__main__":
    unittest.main()
