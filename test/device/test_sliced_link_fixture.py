"""Run the bar launcher and rollback through the real Strata sequencer and allocator."""
import json
from pathlib import Path
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[2]
DRIVER = ROOT / "test/device/sliced_link_fixture.lua"
BOOT = """
arg[0]='test/run.lua'
package.path='test/?.lua;'..package.path
local h=require('helpers')
local c=h.load_strata(); h.finish_startup(c)
local rig=dofile('test/device/driver.lua')
rig.stop_all()
local S=rig.state()
local peers=0
clock.link={get_number_of_peers=function() return params:get('clock_source')==3 and peers or 0 end}
local f=dofile('test/device/sliced_link_fixture.lua')
local token=string.rep('a',32)
local path=_path.audio..'rig/sliced-link-'..token..'.wav'
util.make_dir(_path.audio..'rig/')
local owner_file=assert(io.open(_path.audio..'rig/sliced-link.active','w'))
owner_file:write('{"token":"'..token..'"}'); owner_file:close()
local function released(saved)
  local old=assert(S.lib.data_files.decode(saved)).params
  peers=0
  for _,id in ipairs({'clock_source','clock_tempo','link_quantum','link_start_stop_sync'}) do
    params:set(id,old[id])
  end
end
local function load_source()
  os.remove(path..'.restored') -- each test repetition starts a fresh owned capture
  f.load(token,path)
  local b=S.buffers[8]
  local function announce(seconds)
    c.polls.fire('bufferState',c.polls.buffer_state_value(8,b.loads_sent,seconds))
  end
  if b.awaiting_zero then announce(0) end
  announce(2)
  local dir=S.lib.scenes.scene_data_dir; util.make_dir(dir)
  local file=assert(io.open(dir..'buf8.peaks','w'))
  file:write('strata-peaks 1\\nslot 8\\nframes 96000\\nrate 48000\\ngeneration 1\\npeaks '..string.rep('0.5 ',63)..'0.5\\n')
  file:close(); c.clock.run_for(0.2)
end
"""


class SlicedLinkFixture(unittest.TestCase):
    def execute(self, body):
        self.assertTrue(DRIVER.is_file(), "section 12.2 lacks a production playback fixture")
        proc = subprocess.run(["lua", "-"], input=BOOT + body + "\nh.remove_tree(h.data_root)\n",
                              cwd=ROOT, capture_output=True, text=True, timeout=45)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        return proc.stdout

    def test_real_ordered_slice_dispatch_and_restoration(self):
        self.execute("""
params:set('v1_buf_scan',-0.3); params:set('v1_pan',0.23)
S.lib.sequencer.set_step_attr(2,7,'ratchet',3)
local original=f.snapshot(token,path)
params:set('clock_source',3); params:set('clock_tempo',90); clock.tempo=90; peers=1
load_source()
local ready=f.prepare(token,'repitch',90,'trial')
assert(ready.bars==1 and ready.root==60 and ready.follow=='repitch')
assert(math.abs(ready.rate-0.75)<1e-7 and ready.frames==96000)
local beat=f.arm(token)
assert(beat%4==0 and beat>=clock.get_beats()+8-1e-7)
assert(f.observe(token).launched==false)
c.clock.run_for((beat-clock.get_beats()+4.1)*60/90)
local last=f.stop(token)
assert(last.launched and math.abs(last.wake_beat-beat)<1e-7 and #last.events==9)
for i,e in ipairs(last.events) do
 local n=(i-1)%8+1
 assert(e.step==n and e.voice==1 and e.slice==n and e.region[1]==(n-1)/8 and e.region[2]==1/8)
end
released(original); assert(f.restore(token,path,original))
c.clock.run_for(0.4)
assert(f.snapshot(token,path)==original)
""")

    def test_public_recovery_after_partial_and_terminal_restore(self):
        import os
        import tempfile
        from unittest.mock import patch

        import rig
        import sliced_link_fixture as fixture

        # Matron stays up while a fresh workstation Rig opens a different archive.
        server = BOOT + """
path = os.getenv('FIXTURE_SOURCE')
_G.sliced_setup = function()
  local saved=f.snapshot(token,path)
  params:set('clock_source',3); peers=1
  load_source(); f.prepare(token,'stretch',120,'trial'); released(saved)
  return true
end
local set=params.set
local execute=os.execute
local clear=clear_buffer
_G.fail_at = function(point)
  clear_buffer=function(slot)
    if point=='slot' then error('interrupted slot clear') end
    return clear(slot)
  end
  params.set=function(self,id,...)
    if point=='partial' and id=='v1_follow' then error('interrupted follow restore') end
    return set(self,id,...)
  end
  os.execute=function(command)
    if point=='marker' and command:match('^ln %-%-') then return 1 end
    return execute(command)
  end
  return true
end
_G.reset_sample = function() return S.lib.samples.store_file(path,{}) end
_G.player_pan = function(value) params:set('v1_pan',value); return params:get('v1_pan') end
_G.rig=rig
params:set('v1_pan',-.4)
for command in io.lines() do
  local ok,value=pcall(assert((loadstring or load)('return '..command)))
  io.write(rig.encode_json({ok=ok,value=tostring(value)})..'\\n'); io.stdout:flush()
end
h.remove_tree(h.data_root)
"""
        for phase in ("partial", "marker", "slot"):
            with self.subTest(phase=phase), tempfile.TemporaryDirectory() as directory:
                home = Path(directory)
                token = "a" * 32
                source = home / fixture.norns.RIG_AUDIO / ("sliced-link-" + token + ".wav")
                source.parent.mkdir(parents=True)
                (home / fixture.DATA).mkdir(parents=True)
                with subprocess.Popen(["lua", "-e", server], cwd=ROOT, text=True,
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                      env=dict(os.environ, FIXTURE_SOURCE=str(source))) as matron:
                    class Device:
                        def ssh(self, command, **kwargs):
                            return subprocess.check_output(["sh", "-c", command], cwd=home,
                                                           stderr=subprocess.PIPE, text=True)

                        def lua_file(self, path):
                            pass  # The server has already loaded this exact driver.

                        def lua_value(self, expression, **kwargs):
                            matron.stdin.write(expression + "\n")
                            matron.stdin.flush()
                            row = json.loads(matron.stdout.readline())
                            if not row["ok"]:
                                raise fixture.norns.RigError(row["value"])
                            return row["value"]

                    device = Device()
                    first = rig.Rig("offline", str(home / "original"))
                    retry = rig.Rig("offline", str(home / "another-output"))
                    first.device = retry.device = device
                    try:
                        with patch.object(fixture.norns, "home", return_value=directory), \
                             patch.object(fixture.section12, "wait_empty"), \
                             patch.object(fixture, "wait_writers"), \
                             patch.object(fixture, "wait_idle_reader", return_value={}):
                            with self.assertRaisesRegex(fixture.norns.RigError,
                                                        'interrupted follow|receipt not confirmed|interrupted slot clear'):
                                with fixture.Fixture(first, token):
                                    device.lua_value("sliced_setup()")
                                    device.lua_value(f"fail_at('{phase}')")
                            device.lua_value("fail_at(nil)")
                            owner = fixture.read_owner(device)
                            self.assertIsNotNone(owner)
                            if phase == "slot":
                                self.assertEqual(device.lua_value("rig.state().lib.samples.settings(8).key"), "nil")
                                for field, value in (("key", 72), ("normalize", True)):
                                    encoded = json.dumps(value)
                                    device.lua_value(f"rig.state().lib.samples.set(8,'{field}',{encoded})")
                                    with self.assertRaisesRegex(fixture.norns.RigError, "slot 8"):
                                        fixture.recover(retry)
                                    self.assertEqual(device.lua_value(f"rig.state().lib.samples.settings(8).{field}"),
                                                     encoded)
                                    self.assertEqual(fixture.read_owner(device), owner)
                                    device.lua_value("reset_sample()")
                                self.assertEqual(device.lua_value("rig.state().lib.slices.set_markers(8,{0,24000},true)"),
                                                 "true")
                                with self.assertRaisesRegex(fixture.norns.RigError, "slot 8"):
                                    fixture.recover(retry)
                                self.assertEqual(device.lua_value("rig.state().lib.slices.markers(8)[2]"), "24000")
                                device.lua_value("reset_sample()")
                                self.assertTrue(fixture.recover(retry)["verified"])
                                self.assertIsNone(fixture.read_owner(device))
                                continue
                            self.assertEqual(float(device.lua_value("params:get('v1_pan')")), -.4)
                            # Returning to the fixture's own pan (0) is also a later edit.
                            for edited in (.7, 0):
                                device.lua_value(f"player_pan({edited})")
                                with self.assertRaisesRegex(fixture.norns.RigError, "v1_pan"):
                                    fixture.recover(retry)
                                self.assertEqual(float(device.lua_value("params:get('v1_pan')")), edited)
                                self.assertEqual(fixture.read_owner(device), owner)
                            device.lua_value("player_pan(-.4)")
                            if phase == "partial":
                                # Follow was still the fixture's Stretch value at the interruption.
                                device.lua_value("params:set('v1_follow',3)")
                                with self.assertRaisesRegex(fixture.norns.RigError, "v1_follow"):
                                    fixture.recover(retry)
                                self.assertEqual(int(device.lua_value("params:get('v1_follow')")), 3)
                                self.assertEqual(fixture.read_owner(device), owner)
                                device.lua_value("params:set('v1_follow',2)")
                            self.assertTrue(fixture.recover(retry)["verified"])
                            self.assertIsNone(fixture.read_owner(device))
                    finally:
                        matron.stdin.close()

    def test_shared_source_keeps_the_players_bound_sample(self):
        self.execute("""
local saved=f.snapshot(token,path)
params:set('clock_source',3); peers=1; load_source(); f.prepare(token,'stretch',120,'trial')
released(saved)
load_buffer(7,path)
c.polls.fire('bufferState',c.polls.buffer_state_value(7,S.buffers[7].loads_sent,2))
assert(S.lib.samples.set(7,'key',73))
assert(not pcall(f.restore,token,path,saved))
assert(S.lib.samples.settings(7).key==73 and S.buffers[7].path==path and S.buffers[8].path==path)
clear_buffer(7)
assert(f.restore(token,path,saved))
""")

    def test_refusal_and_interrupted_load_and_arm(self):
        self.execute("""
local original=f.snapshot(token,path)
toggle_voice(2)
assert(not pcall(f.snapshot,token,path) and S.voices[2].active)
toggle_voice(2)
local write=f.load
for _,phase in ipairs({'snapshot','load','armed','foreign'}) do
  if phase~='snapshot' then
    peers=1; params:set('clock_source',3); params:set('clock_tempo',120); load_source()
  end
  if phase=='armed' then
    f.prepare(token,'stretch',120,'trial'); f.arm(token)
  elseif phase=='foreign' then
    local own=S.buffers[8].path; S.buffers[8].path='player.wav'
    assert(not pcall(f.restore,token,path,original) and S.buffers[8].path=='player.wav')
    S.buffers[8].path=own
  end
  released(original); assert(f.restore(token,path,original))
  c.clock.run_for(6)
  assert(f.snapshot(token,path)==original and not S.pattern_playing)
end
""")

    def test_reloaded_matron_can_recover_only_the_owned_slot(self):
        self.execute("""
params:set('v1_pan',-0.4)
local original=f.snapshot(token,path)
params:set('clock_source',3); peers=1
load_source(); f.prepare(token,'stretch',120,'trial')
rig_sliced_link=nil -- lost runtime owner after a Matron reload
local reloaded=dofile('test/device/sliced_link_fixture.lua')
released(original); assert(reloaded.restore(token,path,original))
c.clock.run_for(.4)
assert(reloaded.snapshot(token,path)==original and S.lib.buffers.status(8)=='empty')
assert(reloaded.verify(token,path,original))
params:set('v1_pan',.6); params:set('clock_tempo',91)
assert(not pcall(reloaded.verify,token,path,original))
assert(math.abs(params:get('v1_pan')-.6)<1e-7 and params:get('clock_tempo')==91)
params:set('clock_tempo',120)
-- The host lost the restore reply and never persisted its local acknowledgement.
assert(not pcall(reloaded.restore,token,path,original,1))
assert(math.abs(params:get('v1_pan')-.6)<1e-7)
""")

    def test_retry_without_partial_readback_only_verifies(self):
        self.execute("""
params:set('v1_pan',-.4); local saved=f.snapshot(token,path)
params:set('clock_source',3); peers=1; load_source(); f.prepare(token,'stretch',120,'trial')
S.lib.samples.store_file(path,{}); clear_buffer(8); c.clock.run_for(.5)
rig_sliced_link=nil; released(saved)
-- The host had already authorized rollback. A new Matron lacks a record
-- of which writes landed, even if the current pan equals a fixture value.
local recovered=dofile('test/device/sliced_link_fixture.lua')
for _,pan in ipairs({.7,0}) do
  params:set('v1_pan',pan)
  assert(not pcall(recovered.restore,token,path,saved,1,1))
  assert(math.abs(params:get('v1_pan')-pan)<1e-7)
end
""")

    def test_retry_after_clear_with_lost_matron_owner(self):
        self.execute("""
params:set('v1_pan',-.4); local saved=f.snapshot(token,path)
params:set('clock_source',3); peers=1; load_source(); f.prepare(token,'stretch',120,'trial')
assert(f.quiesce(token,path)=='owned')
S.lib.samples.store_file(path,{}); clear_buffer(8); c.clock.run_for(.5); rig_sliced_link=nil
released(saved); assert(f.restore(token,path,saved,1))
c.clock.run_for(.5); assert(f.snapshot(token,path)==saved)
""")

    def test_foreign_slot_stops_owned_pattern_and_foreign_voice_keeps_its_clock(self):
        self.execute("""
local saved=f.snapshot(token,path)
params:set('clock_tempo',91)
assert(not pcall(f.restore,token,path,saved) and params:get('clock_tempo')==91, 'foreign idle tempo changed')
toggle_voice(2)
assert(not pcall(f.restore,token,path,saved) and params:get('clock_tempo')==91 and S.voices[2].active,
       'unowned clock changed')
toggle_voice(2); params:set('clock_tempo',120); params:set('clock_source',3); peers=1
load_source(); f.prepare(token,'stretch',120,'trial')
local bar=f.arm(token); c.clock.run_for((bar-clock.get_beats()+2)*.5)
S.buffers[8].path='player-owned.wav'
assert(not pcall(f.restore,token,path,saved))
assert(not S.pattern_playing and not S.voices[1].active and S.buffers[8].path=='player-owned.wav')
""")

    def test_a_lost_host_cannot_leave_an_owned_pattern_running(self):
        self.execute("""
local original=f.snapshot(token,path)
params:set('clock_source',3); peers=1
load_source(); f.prepare(token,'stretch',120,'trial'); f.arm(token)
c.clock.run_for(100)
assert(not S.pattern_playing and not S.voices[1].active, 'orphan still sounding')
assert(f.observe(token).expired==true)
released(original); assert(f.restore(token,path,original))
""")


class SlicedLinkEvidence(unittest.TestCase):
    def test_full_minute_requires_real_dispatched_steps_live_reader_and_matched_clock(self):
        import copy
        import sliced_link_fixture as f
        actual = trace("repitch", 90)
        state = actual["settings"]
        token, trial = state["capture_id"], state["trial_id"]
        node = dict(active=True, source=8, left=13, right=14, node=1023, synth="strataGrainBuf",
                    controls=dict(gate=1, bufnumL=13, bufnumR=14, bufFrames=96000, bufRate=1,
                                  bufScan=.75, scanMode=2, followRate=.75, grainSize=.02,
                                  grainDensity=100, pitchShift=1, grainProb=1))
        idle = {"active": False, "group": 32, "stage": 33, "children": [[33,"strataVoiceMix"]]}
        before = dict(state, engine=idle, sha256=f.SOURCE_SHA256)
        events = []
        base = actual["observed"][0]["beat"]
        for i in range(181):
            item = dict(actual["observed"][i%32], beat=base+i/2)
            events.append(item)
        common = dict(capture_id=token, trial_id=trial, expired=False, target_beat=12, armed_beat=3.2, wake_beat=12,
                      source="link", peers=1, bpm=90, quantum=4, voice_source=8,
                      path=state["path"], slot_state="loaded")
        rows = [dict(common, launched=False, beat=11.98, count=0, running="0000000", transport="stopped")]
        for i,item in enumerate(events):
            rows.append(dict(common, launched=True, beat=item["beat"]+.001, count=i+1,
                             last=item, engine=node, running="1000000", transport="playing"))
        stop = dict(rows[-1], events=events, settings=state, overflow=False, sha256=f.SOURCE_SHA256)
        self.assertTrue(hasattr(f, "qualification"), "offline replay lacks an applied-slice evidence gate")
        self.assertEqual(f.qualification(before,rows,stop,90,"repitch")[0], True)
        bad = copy.deepcopy(before); bad["markers"][0] = False
        self.assertFalse(f.qualification(bad,rows,stop,90,"repitch")[0])
        for changed in (dict(active=0), dict(children=[[33,"strataVoiceMix"],[34,"strataGrainBuf"]]),
                        dict(stage=True), dict(group=-1)):
            bad = dict(before, engine={**idle, **changed})
            self.assertFalse(f.qualification(bad,rows,stop,90,"repitch")[0], changed)
        bad = copy.deepcopy([rows, stop])
        for r in [*bad[0], bad[1]]:
            if "engine" in r:
                r["engine"]["left"] = r["engine"]["controls"]["bufnumL"] = -100
        self.assertFalse(f.qualification(before,*bad,90,"repitch")[0])
        for key in ("hit","voice"):
            bad = copy.deepcopy(stop)
            bad["events"][40][key] = True
            self.assertFalse(f.qualification(before,rows,bad,90,"repitch")[0], key)
        for field in ("slice","pitch","region","slot","voice","hit"):
            bad = copy.deepcopy(stop)
            del bad["events"][42][field]
            self.assertFalse(f.qualification(before,rows,bad,90,"repitch")[0],field)
        for field,value in (("bpm",120),("running","1100000"),("trial_id","another"),
                            ("target_beat",16),("count",0),("peers",0),("expired",True)):
            bad=copy.deepcopy(rows); bad[63][field]=value
            self.assertFalse(f.qualification(before,bad,stop,90,"repitch")[0], field)
        for field,value in (("bufnumR",15),("followRate",1),("bufScan",1),("gate",0)):
            bad=copy.deepcopy(rows); bad[2]["engine"]=copy.deepcopy(node); bad[2]["engine"]["controls"][field]=value
            self.assertFalse(f.qualification(before,bad,stop,90,"repitch")[0], field)
        for field in ("path","armed_beat","target_beat","wake_beat","events","sha256","engine"):
            bad=copy.deepcopy(stop); del bad[field]
            self.assertFalse(f.qualification(before,rows,bad,90,"repitch")[0], field)
        self.assertFalse(f.qualification(before,rows[1:],stop,90,"repitch")[0])
        self.assertFalse(f.qualification(before,rows[:20]+rows[80:],stop,90,"repitch")[0])

    def test_another_host_process_restores_the_registered_files_and_retains_foreign_content(self):
        import tempfile
        import sys
        # Two separate runners share only a device directory and the rig's output.
        # The lost process's finally and __exit__ cannot run. ALSA, Matron and
        # scsynth are absent here; file ownership and recovery use the real shell.
        body = """
from pathlib import Path
import os,sys,subprocess
from unittest.mock import patch
import sliced_link_fixture as f
from rig import Rig
home=Path(sys.argv[1]); action=sys.argv[2]
class Device:
    def ssh(self,cmd,**options):
        return subprocess.check_output(['sh','-c',cmd],cwd=home,text=True,stderr=subprocess.PIPE)
    def lua_file(self,path): return ''
    def lua_value(self,expression,**options): return '0'
rig=Rig('offline',str(home/('first' if action=='begin' else 'next')))
rig.device=Device()
source=home/f.norns.RIG_AUDIO/('sliced-link-'+'a'*32+'.wav')
data=home/f.DATA
def invoke(rig,method,*args):
    if method=='snapshot':return 'return {\\n}'
    if method=='restore':
        (home/'pan').write_text('original')
        os.link(home/f.OWNER,str(source)+'.restored')
        if action=='lost': os._exit(74)
        return True
    if method=='verify':
        if (home/'pan').read_text()!='original': raise f.norns.RigError('original pan changed')
        return True
    if method=='quiesce': return 'owned'
    raise AssertionError(method)
with patch.object(f.norns,'home',return_value=str(home)), patch.object(f,'invoke',invoke), \
     patch.object(f.section12,'wait_empty'), patch.object(f,'wait_writers'), \
     patch.object(f,'engine_state',return_value={'active':False,'group':32,'stage':33,'children':[[33,'strataVoiceMix']]}):
    if action=='begin':
        (home/f.norns.RIG_AUDIO).mkdir(parents=True);data.mkdir(parents=True)
        (data/'samples.data').write_text('original')
        f.Fixture(rig,'a'*32).__enter__()
        (data/'samples.data').write_text('changed')
        (data/'buf8.peaks').write_text('fixture')
        source.write_text('foreign')
        os._exit(73)
    if action=='lost':
        f.recover(rig)
        raise AssertionError('unreachable reply')
    if action=='lost-retry':
        (home/'pan').write_text('player')
        try: f.recover(rig)
        except f.norns.RigError as e: assert 'original pan changed' in str(e),e
        else: raise AssertionError('lost response allowed player edit to be reset')
        assert (home/'pan').read_text()=='player' and f.read_owner(rig.device)
        (home/'pan').write_text('original')
        sys.exit(0)
    def clock_guard(rig,directory,capture):
        assert directory==home/'first'/'sliced-link'/('a'*32) and capture=='a'*32
        if action=='clock': raise f.norns.RigError('unowned clock')
        assert action=='partial', 'completed clock guard reran'
    if action=='clock':
        try: f.recover(rig,recover_clock=clock_guard)
        except f.norns.RigError as e: assert 'unowned clock' in str(e)
        else: raise AssertionError('clock dispute lost')
        assert f.read_owner(rig.device) and not (home/'pan').exists()
        sys.exit(0)
    def recorder(rig,directory,capture):
        assert directory==home/'first'/'sliced-link'/('a'*32) and capture=='a'*32
        assert f.read_owner(rig.device)['token']==capture
        if action=='partial': raise RuntimeError('recorder receipt incomplete')
    if action=='partial':
        try: f.recover(rig,recover_clock=clock_guard,recover_recorders=recorder)
        except RuntimeError as e: assert 'recorder receipt incomplete' in str(e)
        else: raise AssertionError('recorder error lost')
        assert f.read_owner(rig.device) and source.read_text()=='foreign'
        (home/'pan').write_text('player')
    elif action=='editing':
        try: f.recover(rig,recover_clock=clock_guard,recover_recorders=recorder)
        except f.norns.RigError as error: assert 'original pan changed' in str(error),error
        else: raise AssertionError('fresh player edit was reset')
        assert (home/'pan').read_text()=='player' and f.read_owner(rig.device)
        (home/'pan').write_text('original')
    elif action=='recover':
        try: f.recover(rig,recover_clock=clock_guard,recover_recorders=recorder)
        except f.norns.RigError as error:
            assert 'changed fixture WAV' in str(error),error
        else: raise AssertionError('foreign file was retired')
        assert source.read_text()=='foreign' and f.read_owner(rig.device)
        assert (data/'samples.data').read_text()=='original' and not (data/'buf8.peaks').exists()
    else:
        source.unlink()
        assert f.recover(rig,recover_clock=clock_guard,recover_recorders=recorder)['verified'] and f.read_owner(rig.device) is None
        assert f.recover(rig) is None
"""
        runs = ((("begin",73),("clock",0),("partial",0),("editing",0),("recover",0),("retire",0)),
                (("begin",73),("lost",74),("lost-retry",0),("recover",0),("retire",0)))
        for stages in runs:
            with tempfile.TemporaryDirectory() as home:
                for phase,code in stages:
                    p=subprocess.run([sys.executable, "-B","-c",body,home,phase],cwd=DRIVER.parent,
                                     text=True,capture_output=True,timeout=20)
                    self.assertEqual(p.returncode,code,p.stderr)
    def test_a_hand_restored_window_keeps_the_player_s_files_from_the_fixture_s_put_back(self):
        import tempfile
        import sys
        # #1792 round 2: the fixture killed inside the window, the settle step
        # failed, the window restored by hand: the fixture's recovery puts
        # nothing of the first run's over the player's files and deletes none
        body = """
from pathlib import Path
import os,sys,subprocess
from unittest.mock import patch
import sliced_link_fixture as f
from rig import Rig
home=Path(sys.argv[1]); action=sys.argv[2]
class Device:
    def ssh(self,cmd,**options):
        return subprocess.check_output(['sh','-c',cmd],cwd=home,text=True,stderr=subprocess.PIPE)
    def lua_file(self,path): return ''
    def lua_value(self,expression,**options): return '0'
rig=Rig('offline',str(home/('first' if action=='begin' else 'next')))
rig.device=Device()
logged=[]
rig.log=logged.append
source=home/f.norns.RIG_AUDIO/('sliced-link-'+'a'*32+'.wav')
data=home/f.DATA
kept=home/'dust/data/strata-kept-2026-12-06'
def invoke(rig,method,*args):
    if method=='snapshot':return 'return {\\n}'
    if method=='restore':
        os.link(home/f.OWNER,str(source)+'.restored')
        return True
    if method in ('verify',): return True
    if method=='quiesce': return 'owned'
    raise AssertionError(method)
with patch.object(f.norns,'home',return_value=str(home)), patch.object(f,'invoke',invoke), \\
     patch.object(f.section12,'wait_empty'), patch.object(f,'wait_writers'), \\
     patch.object(f,'engine_state',return_value={'active':False,'group':32,'stage':33,'children':[[33,'strataVoiceMix']]}):
    if action=='begin':
        (home/f.norns.RIG_AUDIO).mkdir(parents=True); data.mkdir(parents=True)
        (data/'buf8.peaks').write_text('player peaks')
        data.rename(kept); data.mkdir()  # the window: the player's folder set aside
        (data/'buf8.onsets').write_text('first run')
        f.Fixture(rig,'a'*32).__enter__()
        (data/'buf8.peaks').write_text('fixture')
        os._exit(73)
    if action=='begin-before-keep':  # #2045 round 2: killed after original.json, before keep_files
        (home/f.norns.RIG_AUDIO).mkdir(parents=True); data.mkdir(parents=True)
        (data/'buf8.peaks').write_text('player peaks')
        data.rename(kept); data.mkdir()
        (data/'buf8.onsets').write_text('first run')
        def killed(*args, **kwargs):
            (data/'buf8.peaks').write_text('fixture')
            os._exit(73)
        with patch.object(f.norns,'keep_files',side_effect=killed):
            f.Fixture(rig,'a'*32).__enter__()
        raise AssertionError('not killed')
    if action in ('recover-unkept','after-another-unrecorded'):
        # no backup record and none pending: it kept none, or an earlier step's recovery discarded it
        restoration=f.recover(rig)
        assert restoration and restoration['verified'] and restoration['files']=='none pending', restoration
        assert f.read_owner(rig.device) is None, 'the owner file was left behind'
        lines=[line for line in logged if 'sliced Link fixture' in line and 'strata-kept-2026-12-06' in line]
        assert len(lines)==1, logged
        assert 'discarded' not in lines[0].split(' or ')[0] and 'is discarded' not in lines[0], lines[0]
        assert 'no side-file backup of its is pending' in lines[0] and 'kept none' in lines[0], lines[0]
        assert (data/'buf8.peaks').read_text()=='player peaks', 'the player peaks were changed'
        assert not (data/'buf8.onsets').exists(), 'a first-run file was put in the player folder'
        assert f.norns.file_transaction(rig,'inspect') is None
        sys.exit(0)
    if action=='kill-before-save-json':  # #2045: killed between keep_files and file-backup.json
        (home/'first'/'sliced-link'/('a'*32)/'file-backup.json').unlink()
        sys.exit(0)
    if action=='by-hand':  # the settle step failed; the window restored by hand
        for name in ('buf8.peaks','buf8.onsets'): (data/name).unlink()
        data.rmdir(); kept.rename(data)
        sys.exit(0)
    if action=='another-step':  # a later step's recovery discards the backup before the fixture's own
        f.norns.recover_files(rig, f.norns.file_transaction(rig,'inspect'))
        sys.exit(0)
    if action=='reopen':  # #2042: a new window the same day, so its kept folder has window A's name and inode
        data.rename(kept); data.mkdir()
        for name in ('buf8.peaks','buf8.onsets'): (data/name).write_text('window B first run')
        sys.exit(0)
    if action=='reopen-next-day':  # #2044: another window, opened another day
        data.rename(home/'dust/data/strata-kept-2026-12-07'); data.mkdir()
        (data/'buf8.onsets').write_text('window C first run')
        sys.exit(0)
    if action=='recover-in-c':
        restoration=f.recover(rig)
        assert restoration and restoration['files']=='discarded', restoration
        assert {p.name: p.read_text() for p in data.iterdir()}=={'buf8.onsets':'window C first run'}
        lines=[line for line in logged if 'strata-kept-2026-12-06' in line]
        assert len(lines)==2, logged
        for line in lines:  # the live folder is the open window's first-run folder, never the player's
            assert "player's folder holds" not in line and "holds the player's files" not in line, line
            assert 'first-run folder' in line and 'strata-kept-2026-12-07' in line and 'step restore' in line, line
        sys.exit(0)
    if action in ('recover-in-b','after-another-in-b'):
        restoration=f.recover(rig)
        assert restoration and restoration['verified'] and restoration['files']=='discarded', restoration
        assert f.read_owner(rig.device) is None, 'the owner file was left behind'
        held={p.name: p.read_text() for p in data.iterdir()}
        assert held=={'buf8.peaks':'window B first run','buf8.onsets':'window B first run'}, held
        assert action=='after-another-in-b' or any('discarded' in line and 'strata-kept-2026-12-06' in line
                                                   for line in logged), logged
        # #2044: window B is open, so the live folder is its first-run folder (the identity read is logged too)
        for line in [line for line in logged if not line.startswith("the device's set-aside window, as read")]:
            assert "player's folder holds" not in line and "holds the player's files" not in line, line
            assert 'first-run folder' in line and 'step restore' in line, line
        assert f.norns.file_transaction(rig,'inspect') is None
        sys.exit(0)
    # the fixture's recovery ends cleanly (#1795 round 3): its owner file and Matron's receipt retired
    restoration=f.recover(rig)
    assert restoration and restoration['verified'] and restoration['files']=='discarded', restoration
    assert f.read_owner(rig.device) is None, 'the owner file was left behind'
    assert not Path(str(source)+'.restored').exists(), 'the restore receipt was left behind'
    assert any('sliced Link fixture' in line and 'strata-kept-2026-12-06' in line for line in logged), logged
    assert f.recover(rig) is None
    assert (data/'buf8.peaks').read_text()=='player peaks', 'the player peaks were changed'
    assert not (data/'buf8.onsets').exists(), 'a first-run file was put in the player folder'
    assert action=='after-another' or any('discarded' in line and 'strata-kept-2026-12-06' in line
                                          for line in logged), logged
    assert f.norns.file_transaction(rig,'inspect') is None
"""
        for stages in ((("begin", 73), ("by-hand", 0), ("recover", 0)),
                       (("begin", 73), ("by-hand", 0), ("another-step", 0), ("after-another", 0)),
                       # #2042: window B opened the same day before any recovery: nothing of A's goes into B
                       (("begin", 73), ("by-hand", 0), ("reopen", 0), ("recover-in-b", 0)),
                       (("begin", 73), ("by-hand", 0), ("reopen", 0), ("another-step", 0),
                        ("after-another-in-b", 0)),
                       # #2044: another window open, opened another day: both lines say what the live folder is
                       (("begin", 73), ("by-hand", 0), ("reopen-next-day", 0), ("recover-in-c", 0)),
                       # #2045: the window the side files were kept from is known however early the kill came
                       (("begin", 73), ("kill-before-save-json", 0), ("by-hand", 0), ("recover", 0)),
                       (("begin", 73), ("kill-before-save-json", 0), ("by-hand", 0), ("another-step", 0),
                        ("after-another-unrecorded", 0)),
                       # round 2: killed after its receipt, before it kept anything
                       (("begin-before-keep", 73), ("by-hand", 0), ("recover-unkept", 0))):
            with tempfile.TemporaryDirectory() as home:
                for phase, code in stages:
                    p = subprocess.run([sys.executable, "-B", "-c", body, home, phase], cwd=DRIVER.parent,
                                       text=True, capture_output=True, timeout=20)
                    self.assertEqual(p.returncode, code, (phase, p.stdout, p.stderr))

    def test_manifest_binds_source_and_owner_and_readback(self):
        from tempfile import TemporaryDirectory
        import hashlib
        from types import SimpleNamespace
        with TemporaryDirectory() as home:
            import importlib.util
            self.assertIsNotNone(importlib.util.find_spec("sliced_link_fixture"), "no durable device owner")
            import sliced_link_fixture as fixture
            root = Path(home, "dust/audio/strata/rig")
            root.mkdir(parents=True)
            def ssh(cmd, **kwargs):
                return subprocess.check_output(["sh", "-c", cmd], cwd=home, text=True,stderr=subprocess.PIPE)
            device = SimpleNamespace(ssh=ssh)
            owner = {"token":"a"*32, "host":"desk", "evidence":str(Path(home, "original.json")),
                     "sha256":hashlib.sha256(b"test").hexdigest()}
            self.assertIsNone(fixture.read_owner(device))
            fixture.claim_owner(device, owner)
            self.assertEqual(fixture.read_owner(device), owner)
            with self.assertRaises(Exception):
                fixture.claim_owner(device, {**owner,"token":"b"*32})
            with self.assertRaises(Exception):
                fixture.release_owner(device, {**owner,"token":"b"*32})
            self.assertEqual(fixture.read_owner(device), owner)
            fixture.release_owner(device, owner)
            self.assertIsNone(fixture.read_owner(device))

def trace(mode, bpm):
    """Capture the normal engine gates at their actual stub clock timestamps."""
    program = """
local events={}
local insert=table.insert
table.insert=function(t,...)
 if t==c.engine_calls then local item=select(1,...)
   if item.name~='checkCommands' then
     insert(events,{t=util.time(),command=item.name,args=item.args})
   end
 end
 return insert(t,...)
end
local original=f.snapshot(token,path)
params:set('clock_source',3); params:set('clock_tempo',BPM); clock.tempo=BPM; peers=1
load_source(); local state=f.prepare(token,'MODE',BPM,string.rep('b',32))
local start=f.arm(token)
local zero=util.time()+(start-clock.get_beats())*60/BPM
local duration=(start-clock.get_beats()+16-0.00001)*60/BPM
for i=1,math.floor(duration) do c.clock.run_for(1); f.observe(token) end
c.clock.run_for(duration-math.floor(duration))
local final=f.stop(token)
c.clock.run_for(0.13)
local report={launch_beat=start,mode='MODE',bpm=BPM,sample_rate=48000,events=events,expected_hit_frames={}, observed=final.events,settings=state}
for i=0,31 do report.expected_hit_frames[i+1]=math.floor(i*0.5*48000*60/BPM+0.5) end
for _,e in ipairs(events) do e.frame=math.floor((e.t-zero)*48000+0.5);e.t=nil end
h.real_print(rig.encode_json(report))
h.remove_tree(h.data_root)
""".replace("MODE", mode).replace("BPM", str(bpm))
    proc = subprocess.run(["lua", "-"], input=BOOT + program, text=True, cwd=ROOT,
                          capture_output=True, check=True, timeout=45)
    return json.loads(proc.stdout.splitlines()[-1])


if __name__ == "__main__":
    import sys
    if len(sys.argv) == 3 and sys.argv[1] == "--traces":
        folder = Path(sys.argv[2])
        folder.mkdir(parents=True, exist_ok=True)
        for mode, bpm in (("stretch", 90), ("stretch", 120), ("stretch", 160), ("repitch", 90)):
            data = trace(mode, bpm)
            assert len(data["observed"]) == 32
            with (folder / f"{mode}-{bpm}.json").open("x") as file:
                json.dump(data, file)
    else:
        unittest.main()
