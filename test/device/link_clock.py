"""Independent workstation LinkHut against matron's selected Link clock."""
import hashlib
import math
import os
import re
import secrets
import shutil
import subprocess
import time
import uuid
from contextlib import ExitStack, nullcontext
from pathlib import Path

import late
import link_peer
import norns
import section7
import section8_timing as timing
import wavmeasure


CLOCK = ("clock_source", "clock_tempo", "link_quantum", "link_start_stop_sync")
READ = ('table.concat({params:string("clock_source"):lower(),clock.link.get_number_of_peers(),'
        'clock.get_tempo(),params:get("link_quantum"),clock.get_beats()}, " ")')


def read(rig):
    source, peers, bpm, quantum, beat = rig.device.lua_value(READ).split()
    return dict(source=source, peers=int(peers), bpm=float(bpm), quantum=int(quantum), beat=float(beat))


def matched(state, bpm):
    return (state["source"] == "link" and state["peers"] == 1 and state["quantum"] == 4
            and abs(state["bpm"] - bpm) < .01 and math.isfinite(state["beat"]))


def await_device(rig, bpm):
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        value = read(rig)
        if matched(value, bpm):
            return value
        time.sleep(.1)
    raise norns.RigError("second Link peer clock did not match: " + str(value))


def change(rig, text):
    rig.report(text + "; rig.status()", "status")


def device_tempo(rig, bpm, clock_owner=None):
    if clock_owner is not None:
        clock_owner.change({"clock_tempo": bpm})
        return
    change(rig, 'params:set("clock_tempo",%d)' % bpm)


def marker_takes(rig, out, folder):
    if not re.fullmatch(r"false empty 0(?:\.0+)?", rig.device.lua_value(late.STATE)):
        raise norns.RigError("slot 8 must be empty for the Link takes")
    with ExitStack() as cleanup:
        kept = norns.keep_files(rig, late.KEPT)
        cleanup.callback(norns.put_back_files, rig, kept)
        values = late.saved_params(rig, timing.PARAMS)
        cleanup.callback(late.restore_params, rig, values)
        cleanup.callback(timing.clear_slot, rig)
        change(rig, 'params:set("record_feedback",0); params:set("record_loop",1); params:set("record_level",1)')
        timing.sync_capture(rig, out, folder, cleanup)
    if late.saved_params(rig, values) != values or not re.fullmatch(
            r"false empty 0(?:\.0+)?", rig.device.lua_value(late.STATE)):
        raise norns.RigError("recording settings or original empty slot failed to restore")

    def channels(name):
        entry = out["files"][name]
        path = Path(rig.out, entry["path"])
        rate, audio = wavmeasure.read_wav(str(path))
        if rate != timing.RATE or len(audio) != 2 or timing.digest(path) != entry["sha256"]:
            raise ValueError("Link capture WAV has changed")
        return audio
    return timing.measure_clock(out, channels, "link")


def link_clock(rig, mode="peer"):
    if mode == "sliced":
        import sliced_link
        return sliced_link.run(rig, run_clock)
    return run_clock(rig, mode)


def link_binary(mode):
    if mode not in ("peer", "record", "reference", "sliced"):
        raise norns.RigError("link_clock takes peer, record, reference or sliced")
    binary = os.environ.get("STRATA_LINK_HUT")
    if not binary or not Path(binary).is_file() or not os.access(binary, os.X_OK):
        raise norns.RigError("STRATA_LINK_HUT must name the pinned workstation JACK LinkHut")
    if mode in ("reference", "sliced") and not shutil.which("jack_rec"):
        raise norns.RigError("the reference requires jack_rec on the workstation")
    return binary


def run_clock(rig, mode, *, run_id=None, capture=None, clock_owner=None, observe=nullcontext,
              observations=None):
    binary = link_binary(mode)
    idle = ('rig.state().lib.sequencer.play_state() == "stopped" and not rig.state().scene_sequencer_enabled '
            'and not rig.state().scene_transition_active and rig.running() == "0000000"')
    if rig.device.lua_value(idle) != "true":
        raise norns.RigError("Link needs an idle instrument: stop the voices, sequencer and tour and finish the fade")
    if mode == "record" and not re.fullmatch(r"false empty 0(?:\.0+)?", rig.device.lua_value(late.STATE)):
        raise norns.RigError("slot 8 must be empty for the Link takes")
    initial = read(rig)
    if initial["source"] != "internal" or initial["peers"] != 0:
        raise norns.RigError("start on internal clock, disconnected from Link")
    ports = subprocess.check_output(["jack_lsp"], text=True).splitlines()
    if any(port.startswith("LinkHut") for port in ports):
        raise norns.RigError("the workstation JACK server already has a LinkHut client")
    serial = rig.device.ssh("tr -d '\\0' </proc/device-tree/serial-number").strip()
    if not re.fullmatch(r"[0-9a-fA-F]{8,32}", serial) or not int(serial, 16):
        raise norns.RigError("missing device serial")
    out = {} if observations is None else observations
    out.update(rig.this_run(), capture=run_id or uuid.uuid4().hex, mode=mode, initial=initial, files={}, trials={},
               model=section7.board_model(rig), hardware=hashlib.sha256(serial.lower().encode()).hexdigest(),
               engine_broken=list(rig.engine_broken) if rig.engine_broken else None,
               binary_sha256=timing.digest(binary), restored=False)
    context = timing.run_context(out)
    folder = ("12/sliced-link/" if mode == "sliced" else "link/") + out["capture"]
    old = late.saved_params(rig, CLOCK)
    out["original_clock_params"] = old
    def observed_cleanup(stage, action, *args):
        with observe(stage):
            action(*args)

    try:
        with ExitStack() as cleanup, observe("Link acquisition"):
            log = cleanup.enter_context(open(rig.evidence_path(folder, "peer.log", run=context), "w"))
            peer = link_peer.Peer(binary, log)
            cleanup.callback(observed_cleanup, "close Link peer", peer.close)
            peer.wait(enabled=False, peers=0)
            # The host is the only endpoint enabled during this discovery control.
            peer.key("a", enabled=True)
            time.sleep(3)
            out["alone"] = peer.wait(peers=0)
            peer.key("a", enabled=False, peers=0)
            if mode in ("reference", "sliced") and "LinkHut:out_1" not in subprocess.check_output(
                    ["jack_lsp"], text=True).splitlines():
                raise norns.RigError("LinkHut:out_1 is unavailable for the reference recording")
            if clock_owner is None:
                cleanup.callback(late.restore_params, rig, old)
                change(rig, 'params:set("link_start_stop_sync",1); params:set("link_quantum",4); params:set("clock_source",3)')
            else:
                import sliced_clock_owner
                clock_owner.begin(old)
                cleanup.callback(observed_cleanup, "restore Link clock", sliced_clock_owner.recover,
                                 rig, clock_owner.directory, clock_owner.token)
                clock_owner.change({"link_start_stop_sync": 1, "link_quantum": 4, "clock_source": 3},
                                   extra_tempos=(120,))
            time.sleep(2)
            challenge = secrets.choice(range(101, 117))
            device_tempo(rig, challenge, clock_owner)
            time.sleep(.5)
            out["detached"] = dict(device=read(rig), peer=peer.wait(peers=0, enabled=False, bpm=120))
            if (out["detached"]["device"]["source"] != "link" or out["detached"]["device"]["peers"] != 0
                    or abs(out["detached"]["device"]["bpm"] - challenge) >= .01):
                raise norns.RigError("unexpected independent peer before workstation join")
            if clock_owner is not None:
                clock_owner.allow({"clock_tempo": 120})
            peer.key("a", enabled=True, peers=1)
            device_tempo(rig, 120, clock_owner)
            peer.wait(bpm=120, peers=1)
            device_tempo(rig, challenge, clock_owner)
            out["device_to_peer"] = dict(device=await_device(rig, challenge), peer=peer.wait(bpm=challenge, peers=1))
            if clock_owner is not None:
                clock_owner.allow({"clock_tempo": challenge+1})
            peer.key("e", bpm=challenge+1, peers=1)
            out["peer_to_device"] = dict(device=await_device(rig, challenge+1), peer=peer.wait(bpm=challenge+1, peers=1))
            if mode == "record":
                device_tempo(rig, 120)
                out["before_takes"] = dict(device=await_device(rig, 120), peer=peer.wait(bpm=120, peers=1))
                with peer.monitor(enabled=True, peers=1, bpm=120, quantum=4) as monitor:
                    out["during_takes"] = monitor
                    out["raw_markers"] = marker_takes(rig, out, folder)
                out["after_takes"] = dict(device=await_device(rig, 120), peer=peer.wait(bpm=120, peers=1))
                out["marker_measurement"] = out["raw_markers"]
            if mode == "sliced":
                capture(peer, out, folder, context)
            if mode == "reference":
                peer.key(" ", playing=True, peers=1)
                out["reference"] = []
                for bpm in (90, 120, 160):
                    path = Path(rig.evidence_path(folder, "%d.wav" % bpm, run=context))
                    trial = dict(bpm=bpm, path=os.path.relpath(path, rig.out))
                    out["reference"].append(trial)
                    device_tempo(rig, bpm)
                    trial["device"] = await_device(rig, bpm)
                    trial["before"] = peer.wait(bpm=bpm, peers=1, playing=True)
                    rig.save_json(folder, "%d-selected" % bpm, trial, run=context)
                    time.sleep(4 * 60 / bpm)
                    link_peer.measure_output(path, ["LinkHut:out_1"], 60, [peer], trial,
                                             lambda phase: rig.save_json(folder, "%d-%s" % (bpm, phase), trial, run=context))
                peer.key(" ", playing=False)
            peer.key("a", enabled=False, peers=0)
            deadline = time.monotonic() + link_peer.DEADLINE
            while (last := read(rig))["peers"] and time.monotonic() < deadline:
                time.sleep(.2)
            if last["peers"]:
                raise norns.RigError("matron still sees a peer after disconnect")
            out["left"] = dict(device=last, peer=peer.wait(enabled=False, peers=0))
    except Exception as error:
        out["error"] = str(error)
        raise
    finally:
        try:
            with observe("verify clock restoration"):
                out["final_clock_params"] = late.saved_params(rig, CLOCK)
                out["restored"] = out["final_clock_params"] == old and read(rig)["source"] == initial["source"]
        finally:
            with observe("write clock capture"):
                rig.save_json(folder, "capture", out, run=context)
    if not out["restored"]:
        raise norns.RigError("clock settings failed to restore")
    return 0
