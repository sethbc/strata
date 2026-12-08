"""Owned production playback and recovery for the section 12.2 Link takes."""
import hashlib
import json
import math
import os
from pathlib import Path
import re
import shlex
import socket
import time
import uuid

import norns
import section12
import section17

DRIVER = Path(__file__).with_suffix(".lua")
SOURCE_SHA256 = "0f20b83b4f2431fac42893e42ba05b736b07e87e9883201ee99ffe1d6ff3fe4c"
SLOT = 8
FRAMES = 96000
RATE = 48000
OWNER = norns.RIG_AUDIO + "/sliced-link.active"
DATA = "dust/data/strata"
SIDE_FILES = ["buf8.peaks", "buf8.onsets"]
for name in ("buffers.data", "samples.data", "matrix.data"):
    SIDE_FILES.extend([name, name + ".bak", *(name + ".bak." + str(i) for i in range(2, 10))])
ENTRIES = [(DATA, name) for name in SIDE_FILES]
TOKEN = re.compile(r"[a-f0-9]{32}")
DIGEST = re.compile(r"[a-f0-9]{64}")


def require(value, reason):
    if not value:
        raise norns.RigError(reason)


def file_hash(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def remote_program(device, code, *args):
    return device.ssh(shlex.join(["python3", "-B", "-c", code, *args]))


def read_owner(device):
    return json.loads(remote_program(device, """
from pathlib import Path
import sys
p=Path(sys.argv[1])
if p.is_symlink(): raise ValueError("unexpected sliced-link journal link")
print(p.read_text() if p.exists() else "null")
""", OWNER))


def claim_owner(device, owner):
    # The atomic link publishes only a complete and flushed identity. An older
    # claim survives a collision or loss of the reply.
    remote_program(device, """
import os,sys,tempfile
from pathlib import Path
p=Path(sys.argv[1])
with tempfile.NamedTemporaryFile(dir=p.parent, delete=False) as f:
    f.write(sys.argv[2].encode()); f.flush(); os.fsync(f.fileno())
try:
    os.link(f.name,p)
    fd=os.open(str(p.parent),os.O_RDONLY); os.fsync(fd); os.close(fd)
finally:
    os.unlink(f.name)
""", OWNER, json.dumps(owner))
    require(read_owner(device) == owner, "fixture ownership publication unconfirmed")


def matron_restored(device, token):
    answer = remote_program(device, """
from pathlib import Path
import sys
owner=Path(sys.argv[1])
marker=owner.with_name("sliced-link-" + sys.argv[2] + ".wav.restored")
if marker.is_symlink() or (marker.exists() and not marker.samefile(owner)):
    raise ValueError("foreign Matron restore receipt")
print("restored" if marker.exists() else "absent")
""", OWNER, token).strip()
    require(answer in ("restored", "absent"), "Matron restore receipt unavailable")
    return answer == "restored"


def release_owner(device, owner):
    remote_program(device, """
import json,os,sys
from pathlib import Path
p=Path(sys.argv[1])
if p.is_symlink() or json.loads(p.read_text())!=json.loads(sys.argv[2]):
    raise ValueError("fixture owner changed")
marker=p.with_name("sliced-link-" + json.loads(sys.argv[2])["token"] + ".wav.restored")
if marker.is_symlink() or (marker.exists() and not marker.samefile(p)):
    raise ValueError("foreign Matron restore receipt")
if marker.exists(): marker.unlink()
p.unlink()
fd=os.open(str(p.parent),os.O_RDONLY); os.fsync(fd); os.close(fd)
""", OWNER, json.dumps(owner))


def invoke(rig, method, *args):
    def arg(value):
        if isinstance(value, str):
            return norns.repl.lua_string(value.encode())
        if isinstance(value, int):
            return str(value)
        raise TypeError("invalid fixture argument")
    expr = "rig.sliced_link." + method + "(" + ",".join(map(arg, args)) + ")"
    return json.loads(rig.device.lua_value("rig.encode_json(" + expr + ")", wait=15))


def wait_writers(rig):
    section12.script(rig, section12.WAIT_WRITERS, "rig-onset-writers-idle", wait=20)


def side_hashes(rig):
    sums = section17.data_sums(rig)
    return {name: sums.get(name) for name in SIDE_FILES}


def confirmed_source(device, path):
    reply = device.ssh("if test -L {0}; then exit 1; elif test -f {0}; then sha256sum -- {0}; "
                       "elif test ! -e {0}; then echo absent; else exit 1; fi".format(shlex.quote(path)))
    return None if reply.strip() == "absent" else reply.split()[0]


# Read scsynth's actual node, rather than trusting sclang's remembered
# controls. Each request has one fresh response label and a bounded responder.
ENGINE_CONTROLS = ("gate", "bufnumL", "bufnumR", "bufFrames", "bufRate", "bufScan",
                   "scanMode", "followRate", "grainSize", "grainDensity", "pitchShift", "grainProb")


def engine_state(rig):
    mark = "rig-sliced-" + uuid.uuid4().hex
    code = r"""(
var e=Crone.engine, server=e.context.server, grain=e.synths[e.grainKey(0)], key="MARK",
    controls=#[CONTROLS], reply;
if(grain.isNil) {
    var group=e.voiceMixGroup(0).nodeID, stage=e.synths[e.voiceMixKey(0)].nodeID;
    reply=OSCFunc({ |msg|
        if(msg[1]==0 and: { msg[2]==group }) {
            (key ++ " tree " ++ group ++ " " ++ stage ++ " " ++ msg[3..].join(" ")).postln;
            reply.free
        }
    },'/g_queryTree.reply',server.addr);
    SystemClock.sched(0.8,{reply.free;nil});
    server.sendMsg('/g_queryTree',group,0);
} {
    reply=OSCFunc({ |msg|
        if(msg[1]==grain.nodeID and: { msg[2,4..]==controls }) {
            (key ++ " " ++ ([e.grainSource[0],e.buffersL[7].bufnum,e.buffersR[7].bufnum,
                grain.nodeID,grain.defName] ++ msg[3,5..]).join(" ")).postln;
            reply.free
        }
    },'/n_set',server.addr);
    SystemClock.sched(0.8,{reply.free;nil});
    server.sendMsg('/s_get',grain.nodeID,*controls);
};
)""".replace("MARK", mark).replace("CONTROLS", ",".join(ENGINE_CONTROLS))
    reply = rig.device.sc(code, wait=1.2, until=mark + " ")
    words = section12.reply_line(reply, mark + " ").split()
    if words and words[0] == "tree":
        group, stage, count = map(int, words[1:4])
        # A quiescent voice mix group contains only its persistent stage.
        # Nested groups and remaining grains cannot qualify as idle.
        children = []
        if len(words) == 4+3*count and all(kind == "-1" for kind in words[5::3]):
            children = [[int(node), name] for node, name in zip(words[4::3], words[6::3])]
        return dict(active=False, group=group, stage=stage, children=children)
    require(len(words) == len(ENGINE_CONTROLS) + 5, "missing server reader controls")
    source, left, right, node = map(int, words[:4])
    return dict(active=True, source=source, left=left, right=right, node=node, synth=words[4],
                controls=dict(zip(ENGINE_CONTROLS, map(float, words[5:]))))


def idle_reader(row):
    return (isinstance(row, dict) and row.get("active") is False
            and type(row.get("group")) is int and type(row.get("stage")) is int
            and row["group"] > 0 and row["stage"] > 0 and row["group"] != row["stage"]
            and row.get("children") == [[row["stage"], "strataVoiceMix"]]
            and type(row["children"][0][0]) is int)


def wait_idle_reader(rig):
    deadline = time.monotonic() + 10
    while True:
        row = engine_state(rig)
        if idle_reader(row):
            return row
        require(time.monotonic() < deadline, "voice 1 still has a server reader")
        time.sleep(.1)


def evidence_path(owner):
    require(isinstance(owner, dict) and owner.get("host") == socket.gethostname()
            and isinstance(owner.get("token"), str) and TOKEN.fullmatch(owner["token"])
            and isinstance(owner.get("sha256"), str) and DIGEST.fullmatch(owner["sha256"]),
            "fixture recovery owner unavailable")
    path = Path(owner["evidence"])
    require(path.is_absolute() and path.parts[-3:] == ("sliced-link", owner["token"], "original.json")
            and file_hash(path) == owner["sha256"], "original fixture receipt differs")
    return path


def checkpoint(origin, name, publish=False):
    """A durable phase transition bound to the exact immutable original."""
    path = origin.with_name(name + ".json")
    if publish and not path.exists():
        os.link(origin, path)
        directory_fd = os.open(origin.parent, os.O_RDONLY)
        try:
            os.fsync(directory_fd)
        finally:
            os.close(directory_fd)
    require(not path.is_symlink(), "fixture checkpoint is a symlink")
    if not path.exists():
        return False
    require(path.samefile(origin), "fixture checkpoint differs")
    return True


def recover(rig, *, recover_clock=None, recover_recorders=None):
    owner = read_owner(rig.device)
    if owner is None:
        return None
    path = evidence_path(owner)
    original = json.loads(path.read_bytes())
    require(original["token"] == owner["token"], "fixture snapshot owner differs")
    instance = Fixture(rig, owner["token"], recover_clock=recover_clock, recover_recorders=recover_recorders)
    instance.owner, instance.original = owner, original
    instance.restore()
    return instance.restoration


class Fixture:
    def __init__(self, rig, capture_id, *, recover_clock=None, recover_recorders=None):
        require(isinstance(capture_id, str) and TOKEN.fullmatch(capture_id), "invalid capture identity")
        self.rig, self.token = rig, capture_id
        self.recover_clock = recover_clock
        self.recover_recorders = recover_recorders
        self.folder = "sliced-link/" + capture_id
        self.remote = norns.home() + "/" + norns.RIG_AUDIO + "/sliced-link-" + capture_id + ".wav"
        self.restoration = {"verified": False}
        self.owner = self.original = self.trial = None
        self.last_engine = None

    def __enter__(self):
        rig = self.rig
        recover(rig, recover_clock=self.recover_clock, recover_recorders=self.recover_recorders)
        require(confirmed_source(rig.device, self.remote) is None, "fixture path already exists")
        require(not matron_restored(rig.device, self.token), "fixture restoration marker already exists")
        require(norns.file_transaction(rig, "inspect") is None, "another file backup is active")
        section12.wait_empty(rig, SLOT)
        wait_writers(rig)
        rig.device.lua_file(str(DRIVER))
        initial_engine = wait_idle_reader(rig)
        snapshot = invoke(rig, "snapshot", self.token, self.remote)
        require(isinstance(snapshot, str) and snapshot.startswith("return {"), "missing instrument snapshot")
        # the window the side files are about to be kept from, in the receipt before keep_files runs, so the
        # recovery knows it whenever the run is killed (#2045)
        window, window_id = norns.open_window_identity(rig)
        self.original = dict(token=self.token, snapshot=snapshot, engine=initial_engine, files=side_hashes(rig),
                             window=window, window_id=window_id)
        path = Path(rig.out, self.folder, "original.json")
        require(not path.exists(), "this capture ID already has a fixture receipt")
        rig.save_json(self.folder, "original", self.original)
        # Recovery is available across a new host process or evidence folder.
        with path.open("rb") as receipt:
            os.fsync(receipt.fileno())
        folder_fd = os.open(path.parent, os.O_RDONLY)
        try:
            os.fsync(folder_fd)
        finally:
            os.close(folder_fd)
        self.owner = dict(token=self.token, host=socket.gethostname(), evidence=str(path.resolve()),
                          sha256=file_hash(path))
        claim_owner(rig.device, self.owner)
        try:
            # This owner has a unique filesystem journal even when several
            # trials share one rig output directory.
            kept = norns.keep_files(self._backup_rig(), ENTRIES)
            rig.save_json(self.folder, "file-backup", kept.record)
        except BaseException:
            self.restore()
            raise
        return self

    def _kept_record(self, origin):
        """The side-file backup's record this fixture saved at its start
        (file-backup.json beside its receipt); without it (a kill before it
        was saved), the window its receipt recorded before the backup
        (#2045); else {}."""
        path = origin.parent / "file-backup.json"
        if path.exists():
            return json.loads(path.read_bytes())
        if "window" in self.original:
            return {"window": self.original["window"], "window_id": self.original.get("window_id")}
        return {}

    def _backup_rig(self):
        from types import SimpleNamespace
        return SimpleNamespace(device=self.rig.device, out=str(evidence_path(self.owner).parent))

    def load(self, source_path, sha256):
        require(sha256 == SOURCE_SHA256 == file_hash(source_path), "source WAV identity differs")
        require(confirmed_source(self.rig.device, self.remote) is None, "source path occupied")
        self.rig.device.send(str(source_path), self.remote)
        require(confirmed_source(self.rig.device, self.remote) == sha256, "remote source hash differs")
        invoke(self.rig, "load", self.token, self.remote)
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            if self.rig.device.lua_value("rig.state().lib.waveforms.frames(8)") == str(FRAMES):
                return {"path": self.remote, "sha256": sha256, "frames": FRAMES}
            time.sleep(.1)
        raise norns.RigError("source did not publish its waveform")

    def prepare(self, mode, bpm):
        self.trial = uuid.uuid4().hex
        self.last_engine = None
        result = invoke(self.rig, "prepare", self.token, mode, bpm, self.trial)
        result["sha256"] = confirmed_source(self.rig.device, self.remote)
        result["engine"] = wait_idle_reader(self.rig)
        return result

    def arm(self):
        return invoke(self.rig, "arm", self.token)

    def observe(self):
        result = invoke(self.rig, "observe", self.token)
        if result["launched"]:
            now = time.monotonic()
            if self.last_engine is None:
                self.last_engine = now - 1
            elif now - self.last_engine >= 1:
                result["engine"] = engine_state(self.rig)
                self.last_engine = now
        return result

    def stop(self):
        engine = engine_state(self.rig)
        result = invoke(self.rig, "stop", self.token)
        result["engine"] = engine
        result["sha256"] = confirmed_source(self.rig.device, self.remote)
        return result

    def restore(self):
        rig = self.rig
        self.restoration = {"verified": False, "capture_id": self.token}
        try:
            require(read_owner(rig.device) == self.owner, "different active fixture")
            origin = evidence_path(self.owner)
            rig.device.lua_file(str(DRIVER))
            snapshot = self.original["snapshot"]
            restored_here = checkpoint(origin, "instrument-restored")
            if not restored_here and not matron_restored(rig.device, self.token):
                state = invoke(rig, "quiesce", self.token, self.remote)
                require(state in ("owned", "empty"), "unconfirmed fixture ownership")
                if self.recover_clock is not None:
                    self.recover_clock(rig, origin.parent, self.token)
                retry = checkpoint(origin, "restore-authorized")
                authorized = checkpoint(origin, "restore-authorized", publish=state == "owned")
                invoke(rig, "restore", self.token, self.remote, snapshot, int(authorized), int(retry))
                require(matron_restored(rig.device, self.token), "Matron did not acknowledge restoration")
            checkpoint(origin, "instrument-restored", publish=True)
            # Subsequent cleanup can fail after the instrument is back in the
            # player's hands. Recheck it without writing a clock or parameter.
            invoke(rig, "verify", self.token, self.remote, snapshot)
            section12.wait_empty(rig, SLOT)
            wait_writers(rig)
            self.restoration["engine"] = wait_idle_reader(rig)
            self.restoration["instrument"] = True
            record = norns.file_transaction(rig, "inspect")
            # the window the side files were kept in, when it has closed since (#1795 round 3): their
            # backup is then discarded, here or by an earlier step's recovery, and the files are the
            # player's again, never compared with the first run's
            # (#2042: the same window by its kept folder's identity, so one reopened the same day is closed)
            kept_record = record if record is not None else self._kept_record(origin)
            kept_in = kept_record.get("window")
            open_now = norns.open_window_identity(rig)
            closed = kept_in is not None and not norns.same_window(kept_record, *open_now)
            if record is not None:
                require(record.get("owner") == [socket.gethostname(), str(origin.parent)]
                        and [row[:2] for row in record["files"]] == [list(r) for r in ENTRIES],
                        "side files owned by another operation")
                # A retained backup restores and verifies bytes before retirement.
                journal = norns.owner_journal(record)
                # put back only into the data folder it was kept from (#1792 round 2): otherwise the
                # common recovery discards it (logged) or refuses
                if journal.read_text() == "started" and norns.kept_here(rig, record):
                    kept = norns.KeptFiles(record)
                    norns.put_back_files(rig, kept, retain_original=True)
                    require(side_hashes(rig) == self.original["files"], "original side files differ")
                    norns.put_back_files(rig, kept)
                else:
                    norns.recover_files(rig, record)
            if closed:
                require(norns.file_transaction(rig, "inspect") is None, "side-file backup still pending")
                # the live folder: the player's with no window open, else the open window's first run (#2044)
                held = ("the side files are left as the open window's first-run folder holds them (not compared "
                        "with the first run's). %s" % norns.live_folder_text(open_now[0]) if open_now[0] else
                        "the side files are left as the player's folder holds them (not compared with the first "
                        "run's)")
                if record is not None or (origin.parent / "file-backup.json").exists():
                    # a backup was kept: discarded here by recover_files, or by an earlier step's recovery
                    self.restoration["files"] = "discarded"
                    rig.log("sliced Link fixture %s: its side-file backup was kept inside the set-aside window %s, "
                            "which has closed; the backup is discarded %s and %s" % (
                                self.token, kept_in, "now" if record is not None else "(by an earlier step's recovery)",
                                held))
                else:
                    # stopped before it saved its backup's record (#2045, round 2): from the workstation, one it
                    # never kept and one an earlier step's recovery discarded (that recovery's line says so) look alike
                    self.restoration["files"] = "none pending"
                    rig.log("sliced Link fixture %s: its receipt names the set-aside window %s, which has closed, and "
                            "no side-file backup of its is pending: it was stopped before it saved its backup's "
                            "record, so it kept none, or an earlier step's recovery discarded it and logged that; %s"
                            % (self.token, kept_in, held))
            else:
                require(side_hashes(rig) == self.original["files"], "original side files differ")
                self.restoration["files"] = True
            if self.recover_recorders is not None:
                self.recover_recorders(rig, origin.parent, self.token)
                self.restoration["recorders"] = True
            source = confirmed_source(rig.device, self.remote)
            require(source in (None, SOURCE_SHA256), "changed fixture WAV retained for inspection")
            if source is not None:
                remote_program(rig.device, """
import hashlib,sys
from pathlib import Path
p=Path(sys.argv[1])
if p.is_symlink() or hashlib.sha256(p.read_bytes()).hexdigest()!=sys.argv[2]:
    raise ValueError("fixture source changed during restoration")
p.unlink()
""", self.remote, SOURCE_SHA256)
            require(confirmed_source(rig.device, self.remote) is None, "fixture source still present")
            require(rig.device.lua_value("clock.link.get_number_of_peers()") == "0", "Link peer still connected")
            release_owner(rig.device, self.owner)
            self.restoration["verified"] = True
        except BaseException as error:
            self.restoration["error"] = str(error) or type(error).__name__
            raise
        finally:
            rig.save_json(self.folder, "restoration", self.restoration)

    def __exit__(self, typ, error, traceback):
        self.restore()


# The expected score is independent of the per-hit receipts. Settings are
# the readbacks at the beginning and end of a take; do not credit a default
# value in place of an absent setting.
PINNED = {
    "seq_follow_transport": 0, "seq_fill": 0, "seq_chain": 0, "mutation_enabled": 0,
    "filter_mix": 0, "drift_amount": 0, "delay_mix": 0, "reverb_mix": 0, "scatter": 0,
    "scale": 1, "master_density": 1,
}
PINNED.update({"v1_" + name: value for name, value in dict(
    seq_length=8, seq_division=5, seq_swing=50, seq_gate=1, seq_direction=1, seq_misstep=0,
    source=9, buf_pos=0, buf_rate=1, buf_scan=1, grain_pitch=1, grain_size=.02, grain_density=100,
    grain_prob=100, grain_spread=0, grain_mode=1, grain_cloud=1, grain_shape=.5, grain_skew=0,
    reverse=0, detune=0, pitch_jitter=0, pan_jitter=0, size_jitter=0, pan_wander=0,
    quantize=0, intervals=1, arp=1, freeze=0, pan=0, slices=3, scan_mode=3, loop_start=0,
    loop_length=1, amp=.5, mute=0, dry=1, delay_send=0, reverb_send=0, filter_freq=20000,
    filter_mix=0, filter_res=0, filter_type=1, attack=.01, release=.05, note_cap=8).items()})
PINNED.update({"v1_mod_source_" + str(i): 0 for i in range(1, 4)})
PINNED.update({"strata_lfo" + str(i): 0 for i in range(1, 7)})
TARGETS = {"crow", "er301", "jf", "midi", "nb", "txo", "wsyn"}


def near(a, b, tolerance=1e-6):
    return type(a) in (int, float) and math.isfinite(a) and abs(a - b) <= tolerance


def settings(row, bpm, mode):
    ratio = bpm / 120
    integers = ("voice", "slot", "frames", "sample_rate", "root", "bars", "gate", "peers", "quantum", "pool")
    require(all(type(row[k]) is int for k in integers), "invalid settings receipt")
    require(row["voice"] == 1 and row["slot"] == SLOT and row["frames"] == FRAMES and row["sample_rate"] == RATE
            and row["bars"] == 1 and row["file_tempo"] == 120 and row["root"] == 60
            and all(type(n) is int for n in row["markers"]) and row["markers"] == list(range(0, FRAMES, FRAMES//8))
            and row["mode"] == row["follow"] == mode and row["bpm"] == bpm
            and near(row["scan_ratio"], ratio, .01/120) and near(row["rate"], ratio if mode == "repitch" else 1, .01/120)
            and row["locked"] is True and row["gate"] == 0 and 2 <= row["pool"] <= 16,
            "slice mode, playback controls or sample metadata differ")
    require(row["clock_source"] == "link" and row["peers"] == 1 and row["quantum"] == 4
            and near(row["clock_tempo"], bpm, .01), "Link setup differs")
    require(all(near(row["controls"][k], v) for k, v in PINNED.items()), "instrument control differs")
    require(len(row["routes"]) == 7 and all(isinstance(route, dict) and TARGETS.issubset(route) and all(v is False for v in route.values())
            for route in row["routes"]), "outside routes not confirmed off")
    require(len(row["patterns"]) == 7, "missing voice score")
    for voice, pattern in enumerate(row["patterns"]):
        require(pattern["lanes"] == [] and all(type(x) is int for x in pattern["levels"]) and pattern["levels"] == ([12]*8 + [0]*8 if voice == 0 else [0]*16),
                "score levels or lanes differ")
        require(all(type(step["slice"]) is int for step in pattern["steps"]) and pattern["steps"] == ([{"slice": i} for i in range(1, 9)] if voice == 0 else []),
                "slice locks differ")


def reader(row, bpm, mode):
    require(row["active"] is True and row["synth"] == "strataGrainBuf" and row["source"] == SLOT
            and type(row["source"]) is int and type(row["node"]) is int and row["node"] > 0
            and all(type(row[k]) is int and row[k] >= 0 for k in ("left","right")) and row["left"] != row["right"],
            "server reader identity differs")
    want = dict(gate=1, bufnumL=row["left"], bufnumR=row["right"], bufFrames=FRAMES, bufRate=1,
                bufScan=bpm / 120, scanMode=2, followRate=bpm / 120 if mode == "repitch" else 1,
                grainSize=.02, grainDensity=100, pitchShift=1, grainProb=1)
    require(all(near(row["controls"][k],v, .01/120 if k in ("bufScan","followRate") else 1e-6) for k,v in want.items()), "server reader controls differ")
    return row["node"], row["left"], row["right"]


def qualification(before, observations, stopped, bpm, mode):
    """Playback evidence only. Independent JACK launch and audio decide musical timing."""
    try:
        require((mode == "stretch" and bpm in (90,120,160)) or (mode == "repitch" and bpm == 90),
                "unsupported trial")
        require(before["sha256"] == stopped["sha256"] == SOURCE_SHA256 and idle_reader(before["engine"]),
                "source digest or initial reader differs")
        settings(before, bpm, mode)
        settings(stopped["settings"], bpm, mode)
        steady = set(before) - {"engine", "sha256", "clock_tempo", "scan_ratio", "rate"}
        require(all(stopped["settings"].get(k) == before[k] for k in steady),
                "setup changed during the take")
        token, trial = before["capture_id"], before["trial_id"]
        require(TOKEN.fullmatch(token) and TOKEN.fullmatch(trial) and token != trial
                and before["path"].endswith("/sliced-link-" + token + ".wav"), "trial or source identity missing")
        armed, target, wake = stopped["armed_beat"], stopped["target_beat"], stopped["wake_beat"]
        require(type(target) in (int,float) and math.isfinite(target) and target % 4 == 0
                and type(armed) in (int,float) and math.isfinite(armed) and target == 4*(math.ceil(armed/4)+2)
                and near(wake,target,.25) and stopped["overflow"] is False, "missing or late bar launch")
        events = stopped["events"]
        require(isinstance(events,list) and bpm*2 <= len(events) <= 512, "incomplete dispatch history")
        previous_beat = -math.inf
        for index,event in enumerate(events):
            step = index % 8 + 1
            require(all(type(event[k]) is int for k in ("voice", "hit", "step", "slice", "slot"))
                    and all(type(n) in (int,float) for n in event["region"])
                    and event["voice"] == event["hit"] == 1 and event["step"] == event["slice"] == step
                    and event["region"] == [(step-1)/8, 1/8] and type(event["slot"]) is int
                    and 1 <= event["slot"] <= 8 and near(event["pitch"],60)
                    and near(event["beat"], wake + index*.5, .24) and previous_beat < event["beat"],
                    "missing, doubled, reordered or mistimed slice at hit " + str(index+1))
            previous_beat = event["beat"]
        previous_beat = last_engine = None
        last_count, was_started, was_unstarted = 0, False, False
        identity = reader(stopped["engine"], bpm, mode)
        for row in [*observations,stopped]:
            require(row["expired"] is False and type(row["peers"]) is int and type(row["voice_source"]) is int
                    and type(row["count"]) is int and row["capture_id"] == token and row["trial_id"] == trial and row["target_beat"] == target and row["armed_beat"] == armed
                    and row["peers"] == 1 and row["source"] == "link" and row["quantum"] == 4
                    and near(row["bpm"], bpm, .01) and row["path"] == before["path"]
                    and row["slot_state"] == "loaded" and row["voice_source"] == SLOT,
                    "trial, clock or source identity differs")
            beat, count = row["beat"], row["count"]
            require(type(beat) in (int,float) and math.isfinite(beat)
                    and (previous_beat is None or 0 <= beat-previous_beat <= bpm/60*2),
                    "voice or transport observation gap")
            previous_beat = beat
            if row["launched"] is True:
                require(was_unstarted and row["wake_beat"] == wake and row["running"] == "1000000"
                        and row["transport"] == "playing" and type(count) is int and max(1,last_count)<=count<=len(events)
                        and row["last"] == events[count-1] and 0 <= beat-row["last"]["beat"] < .75,
                        "live voice, observed dispatch or launch differs")
                was_started, last_count = True, count
                if "engine" in row:
                    require(reader(row["engine"], bpm, mode) == identity, "server reader changed")
                    last_engine = beat
                require(beat-(last_engine if last_engine is not None else wake) <= bpm/60*3,
                        "missing in-take server reader observation")
            else:
                require(row["launched"] is False and not was_started and count == 0 and row["running"] == "0000000"
                        and row["transport"] == "stopped" and beat <= wake, "unstarted observation differs")
                was_unstarted = True
        require(was_started and last_count == len(events) and previous_beat >= wake+bpm,
                "instrument did not cover a full minute")
        return True, {"source": SOURCE_SHA256, "steps": len(events), "node": identity[0], "target_beat": target}
    except (norns.RigError, KeyError, IndexError, TypeError, ValueError, OverflowError) as error:
        return False, {"reason": str(error)}
