"""#1379 and #1382 on the device (`step late_load_start`, `step late_take`),
each with the timing forced and checked, never assumed:

- #1379: voice 1 on buffer 8 (empty), the long file's load and the voice's
  start sent in one Lua chunk, the slot's status read in that chunk (so
  the voice starts while the slot reads empty: the engine's length report
  cannot come between); Strata's output recorded, its level measured from
  just after the length arrived. Once in wrap, once in one shot.
- #1382: a 1 s replace take of buffer 8 sent while sclang is held busy (a
  loop in its REPL) for longer than the take and its fallback, so the
  script settles the slot before the engine has even begun the take; the
  slot's state polled from the send until the take ends.

Voice 1's source and scan mode, the record params, buffer 8 (cleared
after), its peaks file, buffers.data and the scratch take are put back."""
import os
import time

import judge
import norns
import section3
import wavmeasure

SECTION = "late"
DATA = "dust/data/strata"
RIG_AUDIO = norns.RIG_AUDIO
KEPT = [(DATA, "buf8.peaks"), (DATA, "buffers.data"), ("dust/audio/strata/scratch", "buf8.wav")]
BUFFER_SOURCE = 9  # v1_source's option for buffer 8 (synth, buf 1 ... buf 8, ...)
SILENT_DB = judge.LATE_SILENT_DB
LOAD_AT_S, AFTER_S = 3.5, 3.0  # the load 3.5 s into the recording (jack_rec has joined); measured 3 s after the length
HOLD_S, TAKE_S = 9.0, 1.0  # sclang held 9 s: past the take's 1 s and its 5 s fallback
STATE = ('(function() local S = rig.state(); local b = S.buffers[8]; return tostring(b.recording) .. " " .. '
         'S.lib.buffers.status(8) .. " " .. tostring(b.seconds) end)()')


def quiet_strata(rig, poll_s=0.25, limit_s=60):
    """The scene tour and the patterns stopped (a set's tour recalls scenes
    and its patterns start voices, which would sound in a trial), then any
    scene fade the tour had started waited out (its end sets the scene's
    discrete keys, a voice's type among them, over what a step has set):
    what ran, for unquiet_strata."""
    kept = {"tour": rig.device.lua_value("rig.state().scene_sequencer_enabled == true") == "true",
            "patterns": rig.device.lua_value("rig.state().pattern_playing == true") == "true"}
    rig.report('params:set("scene_sequencer_enabled", 0); if rig.state().pattern_playing then pattern_toggle() end; '
               'rig.stop_all(); rig.status()', "status")
    began = time.time()
    while rig.device.lua_value("rig.state().scene_transition_active == true") == "true" and \
            time.time() - began < limit_s:
        time.sleep(poll_s)
    rig.report("rig.stop_all(); rig.status()", "status")
    return kept


def unquiet_strata(rig, kept):
    """The tour and the patterns put back as quiet_strata found them."""
    text = ""
    if kept.get("tour"):
        text += 'params:set("scene_sequencer_enabled", 1); '
    if kept.get("patterns"):
        text += "if not rig.state().pattern_playing then pattern_toggle() end; "
    if text:
        rig.report(text + "rig.status()", "status")


def saved_params(rig, ids):
    return {i: rig.device.lua_value('params:get("%s")' % i) for i in ids}


def restore_params(rig, values):
    rig.report("%s rig.status()" % " ".join('params:set("%s", %s);' % (k, v) for k, v in values.items()), "status")


def wait_status(rig, wanted, limit):
    began = time.time()
    while time.time() - began < limit:
        if rig.device.lua_value("rig.state().lib.buffers.status(8)") in wanted:
            return time.time()
        time.sleep(0.1)
    return None


def load_trial(rig, mode, long_path, preload=False):
    """One voice started on buffer 8, empty, in `mode`: with the long file's
    load sent in the same chunk, measured from just after its length
    arrives; with long_path None (the proof), no load, measured 2 s after
    the start (it must be silent, or the measure is blind); with preload,
    the control: the file loaded first, the voice started once the slot
    reads loaded, measured from its start."""
    index = ["wrap", "bounce", "one shot"].index(mode) + 1
    rig.report('rig.stop_all(); params:set("v1_mute", 0); clear_buffer(8); params:set("v1_scan_mode", %d); '
               'params:set("v1_source", %d); rig.goto_page("MAIN"); rig.status()' % (index, BUFFER_SOURCE), "status")
    wait_status(rig, ("empty",), 10)
    time.sleep(3)  # the reverb's tail of what played before
    if preload:
        rig.device.lua('load_buffer(8, "%s")' % long_path, wait=0.5)
        wait_status(rig, ("loaded",), 30)
    time.sleep(1)
    name = "late-load-%s%s" % (mode.replace(" ", "-") if long_path else "proof", "-control" if preload else "")
    handle = rig.record_start(LOAD_AT_S + 2 + AFTER_S + 1, name)
    time.sleep(LOAD_AT_S)
    load = 'load_buffer(8, "%s"); ' % long_path if long_path and not preload else ""
    reply = rig.device.lua('%slocal status = rig.state().lib.buffers.status(8); toggle_voice(1); '
                           'print("rig-late " .. status)' % load, wait=3, until="rig-late")
    status = reply.split("rig-late ")[-1].split()[0] if "rig-late " in reply else None
    began = time.time()
    loaded_at = wait_status(rig, ("loaded",), 30) if long_path and not preload else began + (0 if preload else 2)
    time.sleep(max(0, loaded_at + AFTER_S + 0.5 - time.time()))
    rig.report("rig.stop_all(); rig.status()", "status")
    local, _ = rig.record_finish(handle, SECTION, keep=True)
    rate, channels = wavmeasure.read_wav(local)
    trial = {"mode": mode, "status_at_start": status, "control": preload, "started_s": round(began - handle["started"], 2),
             "levels_1s": [round(max(wavmeasure.passage_db(c[i:i + rate]) for c in channels[:2]), 1)
                           for i in range(0, len(channels[0]) - rate + 1, rate)],
             "length_s": float(rig.device.lua_value("rig.state().buffers[8].seconds") or 0)}
    # placed by the sound's own onset: jack_rec starts 1-2 s after record_start, so wall times place nothing here
    onsets = [wavmeasure.onset(c[int(rate * 0.5):], rate, level_db=SILENT_DB) for c in channels[:2]]
    onset = min([o for o in onsets if o is not None], default=None)
    onset = None if onset is None else onset + 0.5
    trial["onset_s"] = onset
    if loaded_at is None:
        trial.update(after_db=-150.0, silent=True, why="the slot never loaded")
    elif onset is None:
        trial.update(after_db=round(max(wavmeasure.passage_db(c[int(rate * 0.5):]) for c in channels[:2]), 2),
                     silent=True, loaded_after_s=round(loaded_at - began, 2))
    else:
        heard = [c[int(rate * (onset + 0.3)):int(rate * (onset + AFTER_S - 0.2))] for c in channels[:2]]
        level = max(wavmeasure.passage_db(c) for c in heard)
        trial.update(after_db=round(level, 2), silent=level < SILENT_DB, loaded_after_s=round(loaded_at - began, 2))
        trial["before_db"] = round(max(wavmeasure.passage_db(c[int(rate * 0.5):int(rate * max(0.6, onset - 0.2))])
                                       for c in channels[:2]), 2)
    os.remove(local)
    return trial


def late_load_start(rig, modes="wrap,one shot"):
    """#1379 (see the module's note), after the proof trial."""
    long_path = section3.make_signals(rig)["long"]
    values = saved_params(rig, ["v1_source", "v1_scan_mode", "v1_release"] + ["v%d_mute" % v for v in range(1, 8)])
    kept = norns.keep_files(rig, KEPT)
    out = {"trials": []}
    rig.listen(SECTION)
    try:
        # the other voices muted (their releases, up to 30 s, would sound in a trial) and voice 1's release short
        rig.report('for v = 2, 7 do params:set("v" .. v .. "_mute", 1) end; params:set("v1_release", 0.1); '
                   'rig.status()', "status")
        out["proof"] = load_trial(rig, "wrap", None)
        for mode in modes.split(","):
            out["trials"].append(load_trial(rig, mode, long_path))
            out["trials"].append(load_trial(rig, mode, long_path, preload=True))
    finally:
        rig.report("rig.stop_all(); clear_buffer(8); rig.status()", "status")
        restore_params(rig, values)
        norns.put_back_files(rig, kept)
    out["consoles"], out["faults"] = rig.quiet()
    rig.save_json(SECTION, "late-load-start", out)
    rig.verdict("#1379", *judge.late_load_start(out), evidence="late/late-load-start.json")
    return 0


BUSY_SC = ('(var until = Main.elapsedTime + %s; while { Main.elapsedTime < until } { 1000.do({ 1.0.sqrt }) }; '
           'postln("rig-busy-done"))')


def take_trial(rig, hold):
    """One 1 s replace take of buffer 8 (empty), sent with sclang held busy
    for `hold` s (0: not held, the control): the slot's state polled from
    the send for the hold and 10 s more."""
    rig.report('rig.stop_all(); clear_buffer(8); rig.status()', "status")
    wait_status(rig, ("empty",), 10)
    time.sleep(1)
    if hold:
        rig.device.sc(BUSY_SC % hold, wait=0.3)
        time.sleep(0.3)
    sent = time.time()
    rig.device.lua("record_buffer(8)", wait=0.5)
    out = {"blocked_s": hold, "duration_s": TAKE_S, "timeline": []}
    while time.time() - sent < hold + 10:
        recording, status, seconds = rig.device.lua_value(STATE).split()
        out["timeline"].append({"t": round(time.time() - sent, 2), "recording": recording == "true",
                                "status": status, "seconds": float(seconds)})
        time.sleep(0.25)
    return out


def late_take(rig):
    """#1382 (see the module's note), after its control (the same take, sclang not held)."""
    ids = ["record_duration", "record_feedback", "record_loop", "record_source", "record_threshold", "record_sync"]
    values = saved_params(rig, ids)
    kept = norns.keep_files(rig, KEPT)
    rig.listen(SECTION)
    try:
        rig.report('params:set("record_duration", %s); params:set("record_feedback", 0); params:set("record_loop", 1); '
                   'params:set("record_source", 1); params:set("record_threshold", 1); params:set("record_sync", 1); '
                   'rig.status()' % TAKE_S, "status")
        control = take_trial(rig, 0.0)
        out = take_trial(rig, HOLD_S)
        out["control"] = control
    finally:
        rig.report("rig.stop_all(); clear_buffer(8); rig.status()", "status")
        restore_params(rig, values)
        norns.put_back_files(rig, kept)
    out["consoles"], out["faults"] = rig.quiet()
    rig.save_json(SECTION, "late-take", out)
    rig.verdict("#1382", *judge.late_take(out), evidence="late/late-take.json")
    return 0
