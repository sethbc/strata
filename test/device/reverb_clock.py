"""Measure a 16.1/16.2 live-return event on the recorder's device, over its loopback REPLs."""
import json
import sys
import time
import uuid
from types import SimpleNamespace

import norns
import section16

# The live B can mask the 0.05-scale hold proof. Use the rig's half-scale
# calibration pulse outside the musical windows. Prepare the definition
# before timing and acknowledge the second pulse by the node's own end.
MARKER_DEF = r"""({
    var s=Crone.server, id=UniqueID.next, reader;
    reader=OSCFunc({ "%s".postln }, '/synced', s.addr, argTemplate:[id]).oneShot;
    SystemClock.sched(4,{reader.free;nil});
    SynthDef(\rig16LiveMarker, {
        var t=Impulse.ar(0);
        Out.ar(0, ((t + DelayN.ar(t, 1, 1)) * 0.5)!2);
        Line.ar(0,1,1.02,doneAction:2)
    }).send(s, ['/sync',id])
}.value)"""
MARKER_PLAY = r"""({
    var s=Crone.server, id=s.nextNodeID, reader;
    reader=OSCFunc({ "%s".postln }, '/n_end', s.addr, argTemplate:[id]).oneShot;
    SystemClock.sched(4,{reader.free;nil});
    s.sendMsg('/s_new', \rig16LiveMarker, id, 1, 0)
}.value)"""

# On the same audio blocks, tap the two channels actually feeding the FDN
# and the two it returns. This node only reads buses. The quarter-second
# envelopes describe source movement independently of the WAV verdict.
SOURCE_BANDS = [220, 990, 1980, 3960, 7920]
SOURCE_METER = r"""({
    var s=Crone.server, e=Crone.engine, id=s.nextNodeID, reader;
    var input=e.mixBus(\reverbSendPost).index, output=e.mixBus(\reverbReturn).index;
    var def=SynthDef(\rig16SourceSpectrum, {
        var trig=Impulse.kr(4), frame=PulseCount.kr(trig);
        var levels=(In.ar(input,2) ++ In.ar(output,2)).collect({ |signal|
            %s.collect({ |hz| Amplitude.kr(BPF.ar(signal,hz,0.23156),0.03,0.03).ampdb.max(-150) })
        }).flat;
        SendReply.kr(trig,'/rig16SourceSpectrum',[frame] ++ levels);
        Line.kr(0,1,3.2,doneAction:2)
    });
    reader=OSCFunc({ |msg|
        ("%s " ++ msg.drop(3).join(" ")).postln;
        if(msg[3] == 13) { "%s-end".postln }
    },'/rig16SourceSpectrum',s.addr,argTemplate:[id]);
    SystemClock.sched(5,{reader.free; s.sendMsg('/d_free',\rig16SourceSpectrum); nil});
    def.send(s,['/s_new',\rig16SourceSpectrum,id,1,0])
}.value)"""


def source_spectrum(rig):
    """Retain each received frame, even when the observation ends early."""
    token = "rig16-source-" + uuid.uuid4().hex
    row = {"bands_hz": SOURCE_BANDS, "channels": ["input_l", "input_r", "return_l", "return_r"],
           "frames": [], "times": [time.monotonic(), None]}
    try:
        reply = rig.device.sc(SOURCE_METER % (SOURCE_BANDS, token, token), wait=6, until=token + "-end")
        for line in reply.splitlines():
            fields = line.split()
            if len(fields) == 22 and fields[0] == token:
                frame = [float(field) for field in fields[1:]]
                if all(section16.number(value) for value in frame):
                    row["frames"].append(frame)
        if ([frame[0] for frame in row["frames"]] != list(range(1, 14)) or
                token + "-end" not in [line.strip() for line in reply.splitlines()]):
            row["error"] = "incomplete concurrent source/return probe"
    except (norns.RigError, OSError, ValueError) as error:
        row["error"] = str(error)
    finally:
        row["times"][1] = time.monotonic()
    return row


def sc_ack(rig, code, token):
    reply = rig.device.sc(code % token, wait=5, until=token)
    if token not in [line.strip() for line in reply.splitlines()]:
        raise norns.RigError("unconfirmed marker " + token)


def measure(rig, action, before, after):
    """One event. Keep the send and last observation even on a partial reply."""
    if action == "spectrum":
        return source_spectrum(rig)
    token = "rig-live-" + uuid.uuid4().hex
    row = {"before": None, "after": None, "times": [None, None]}
    marker = action in ("opening", "closing")
    key = "b_gate" if action == "b" else "frozen"
    try:
        if marker:
            sc_ack(rig, MARKER_DEF, token + "-ready")
        elif action == "b":
            # A stopped three seconds ago. Even a released/untracked source voice
            # still on the server invalidates the silent B starting state.
            row["tree"] = section16.live_tree(rig)
            row["before"] = section16.live_voice_present(row["tree"])
        else:
            row["before"] = section16.read_stage(rig, key, before)
        row["times"][0] = time.monotonic()
        if marker:
            sc_ack(rig, MARKER_PLAY, token + "-ended")
            # The second click is exactly one second after the first.
            row["times"][1] = time.monotonic() - 1
            row["after"] = 1
        else:
            command = 'toggle_voice(7)' if action == "b" else 'params:set("reverb_freeze", %d)' % after
            reply = rig.device.lua(command + '; print("' + token + '")', wait=3, until=token)
            if token not in [line.strip() for line in reply.splitlines()]:
                raise norns.RigError("unconfirmed matron " + action)
            row["after"] = section16.read_stage(rig, key, after)
            row["times"][1] = time.monotonic()
    except (norns.RigError, OSError, RuntimeError, ValueError) as error:
        row["error"] = str(error)
    finally:
        if marker:
            try:
                sc_ack(rig, r'(Crone.server.sendMsg("/d_free", \rig16LiveMarker); "%s".postln)', token + "-cleared")
            except (norns.RigError, OSError) as error:
                row["error"] = (row.get("error", "") + " " + str(error)).strip()
    return row


if __name__ == "__main__":
    action, before, after = sys.argv[1:]
    if action not in ("opening", "closing", "b", "release", "delayed", "spectrum") or {before, after} - {"0", "1"}:
        raise ValueError("invalid live event")
    rig = SimpleNamespace(device=norns.Device("127.0.0.1"))
    print(json.dumps(measure(rig, action, int(before), int(after))))
