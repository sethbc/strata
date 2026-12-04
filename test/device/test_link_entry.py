"""Link's public rig entry, with real driver Lua on an offline transport."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

import link_clock
import norns
import sections


LUA = shutil.which("lua") or shutil.which("luajit")
ROOT = Path(__file__).resolve().parents[2]


class Instrument:
    def __init__(self, mask, transport="stopped"):
        self.device = self
        self.sent = []
        self.engine_broken = None
        self.save_json = Mock()
        self.setup = '''
dofile("test/device/driver.lua")
local S = {voices={}, constants={NUM_VOICES=7}, lib={sequencer={}}}
local transport = "%s"
function S.lib.sequencer.play_state() return transport end
S.pattern_playing = transport=="playing"
for i=1,7 do S.voices[i]={active=("%s"):sub(i,i)=="1"} end
function rig.state() return S end
function rig.status() end
function toggle_voice(i) S.voices[i].active = not S.voices[i].active end
function pattern_toggle() transport="stopped"; S.pattern_playing=false end
function pattern_clock_start() transport="playing"; S.pattern_playing=true end
local clock_params = {clock_source=1, clock_tempo=119, link_quantum=3, link_start_stop_sync=2}
params={set=function(_, key, value) clock_params[key]=value end,
        get=function(_, key) return clock_params[key] end,
        string=function() return clock_params.clock_source==1 and "internal" or "link" end}
clock={get_tempo=function() return clock_params.clock_tempo end, get_beats=function() return 10 end,
       link={get_number_of_peers=function() return 0 end}}
''' % (transport, mask)

    def ssh(self, command):
        return "a123beef"

    def this_run(self):
        return {"commit": "12345678", "date": "2026-12-03"}

    def report(self, code, kind):
        self.sent.append(code)

    def lua_value(self, code):
        program = "\n".join([self.setup, *self.sent, "io.write(tostring(" + code + "))"])
        return subprocess.run([LUA, "-"], cwd=ROOT, input=program, text=True, capture_output=True,
                              check=True).stdout


@unittest.skipUnless(LUA, "needs Lua for the rig driver")
class LinkEntry(unittest.TestCase):
    def test_missing_peer_never_stops_manual_voices(self):
        for mode in ("peer", "reference"):
            with self.subTest(mode=mode), patch.dict(os.environ, STRATA_LINK_HUT=""):
                rig = Instrument("0010100")
                with self.assertRaisesRegex(norns.RigError, "STRATA_LINK_HUT"):
                    sections.run_step(rig, "link_clock", mode)
                self.assertEqual(rig.lua_value("rig.running()"), "0010100")
                self.assertEqual(rig.lua_value("rig.state().lib.sequencer.play_state()"), "stopped")
                self.assertEqual(rig.sent, [])

    def test_link_refuses_live_voices_or_transport_before_changing_the_instrument(self):
        for mode in ("peer", "reference", "record"):
            for mask, transport in (("0010100", "stopped"), ("0000000", "playing"),
                                    ("0000000", "armed")):
                with self.subTest(mode=mode, transport=transport), \
                        patch.dict(os.environ, STRATA_LINK_HUT=sys.executable), \
                        patch.object(link_clock.subprocess, "check_output", return_value=""), \
                        patch("shutil.which", return_value="/bin/jack_rec"):
                    rig = Instrument(mask, transport)
                    with self.assertRaisesRegex(norns.RigError, "idle"):
                        sections.run_step(rig, "link_clock", mode)
                    self.assertEqual(rig.lua_value("rig.running()"), mask)
                    self.assertEqual(rig.lua_value("rig.state().lib.sequencer.play_state()"), transport)
                    self.assertEqual(rig.sent, [])

    def test_reference_requires_the_workstation_recorder_before_touching_matron(self):
        rig = Instrument("0000000")
        with patch.dict(os.environ, STRATA_LINK_HUT=sys.executable), patch("shutil.which", return_value=None), \
                patch.object(link_clock.subprocess, "check_output", return_value=""), \
                self.assertRaisesRegex(norns.RigError, "jack_rec"):
            sections.run_step(rig, "link_clock", "reference")
        self.assertEqual(rig.sent, [])

    def test_reference_checks_its_output_port_before_changing_clocks(self):
        rig = Instrument("0000000")
        with tempfile.TemporaryDirectory() as folder:
            rig.evidence_path = lambda directory, name, run: Path(folder, name)
            with patch.dict(os.environ, STRATA_LINK_HUT=sys.executable), \
                    patch("shutil.which", return_value="/bin/jack_rec"), \
                    patch.object(link_clock.subprocess, "check_output", return_value=""), \
                    patch.object(link_clock.link_peer, "Peer"), patch.object(link_clock.time, "sleep"), \
                    self.assertRaisesRegex(norns.RigError, "LinkHut:out_1"):
                sections.run_step(rig, "link_clock", "reference")
        self.assertEqual(rig.sent, [])

    def test_admitted_peer_and_reference_restore_clock_and_transport(self):
        for mode in ("peer", "reference"):
            for interrupt in (False, True):
                with self.subTest(mode=mode, interrupt=interrupt), tempfile.TemporaryDirectory() as folder:
                    rig = Instrument("0000000")
                    rig.out = folder
                    rig.evidence_path = lambda directory, name, run: Path(folder, name)
                    def elapsed(_seconds):
                        if interrupt and rig.lua_value('params:get("clock_source")') == "3":
                            raise KeyboardInterrupt("Link clock selected")
                    with patch.dict(os.environ, STRATA_LINK_HUT=sys.executable), \
                            patch("shutil.which", return_value="/bin/jack_rec"), \
                            patch.object(link_clock.subprocess, "check_output", side_effect=["", "LinkHut:out_1"]), \
                            patch.object(link_clock.link_peer, "Peer"), patch.object(link_clock, "await_device"), \
                            patch.object(link_clock.link_peer, "measure_output"), \
                            patch.object(link_clock.time, "sleep", elapsed):
                        if interrupt:
                            with self.assertRaisesRegex(KeyboardInterrupt, "Link clock selected"):
                                sections.run_step(rig, "link_clock", mode)
                        else:
                            self.assertEqual(sections.run_step(rig, "link_clock", mode), 0)
                    self.assertEqual(rig.lua_value("rig.running()"), "0000000")
                    self.assertEqual(rig.lua_value("rig.state().lib.sequencer.play_state()"), "stopped")
                    self.assertEqual([rig.lua_value('params:get("%s")' % key) for key in link_clock.CLOCK],
                                     ["1", "119", "3", "2"])
