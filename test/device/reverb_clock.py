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

def sc_ack(rig, code, token):
    reply = rig.device.sc(code % token, wait=5, until=token)
    if token not in [line.strip() for line in reply.splitlines()]:
        raise norns.RigError("unconfirmed marker " + token)


def measure(rig, action, before, after):
    """One event. Keep the send and last observation even on a partial reply."""
    token = "rig-live-" + uuid.uuid4().hex
    row = {"before": None, "after": None, "times": [None, None]}
    marker = action in ("opening", "closing")
    key = "b_gate" if action == "b" else "frozen"
    try:
        if marker:
            sc_ack(rig, MARKER_DEF, token + "-ready")
        elif action == "b":
            # A stopped three seconds ago. Even a released/untracked saw
            # still on the server invalidates the silent B starting state.
            row["tree"] = section16.live_tree(rig)
            row["before"] = section16.saw_present(row["tree"])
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
    if action not in ("opening", "closing", "b", "release", "delayed") or {before, after} - {"0", "1"}:
        raise ValueError("invalid live event")
    rig = SimpleNamespace(device=norns.Device("127.0.0.1"))
    print(json.dumps(measure(rig, action, int(before), int(after))))
