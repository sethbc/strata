"""Section 3 of the hardware check (#6), buffers and files, and #1276's
save latency measurement. Each step is a function of a Rig (rig.py),
registered in sections.STEPS. See docs/notes/test-harness/device-rig.md.
"""
import json
import os
import re
import shlex
import time

import judge
import norns
import rig as rig_module
import wavmeasure

SECTION = "3"
AUDIO = "dust/audio/strata"
RIG_AUDIO = rig_module.RIG_AUDIO


def make_signals(rig):
    """The test files, made with sox on the device in the rig's audio
    folder: a 440 Hz tone at 44.1 kHz and at 48 kHz (20 s), and a long
    file (120 s of a slow sweep under pink noise, 48 kHz)."""
    rig.device.ssh(
        "mkdir -p {d} && cd {d} && "
        "( [ -f tone440-44k.wav ] || sox -n -r 44100 -c 2 -b 16 tone440-44k.wav synth 20 sine 440 gain -6 ) && "
        "( [ -f tone440-48k.wav ] || sox -n -r 48000 -c 2 -b 16 tone440-48k.wav synth 20 sine 440 gain -6 ) && "
        "( [ -f long-120s.wav ] || sox -n -r 48000 -c 2 -b 16 long-120s.wav synth 120 sine 100:2000 pinknoise "
        "remix 1,2 1,2 gain -12 )".format(d=RIG_AUDIO), timeout=120)
    return {"tone44": norns.home() + "/%s/tone440-44k.wav" % RIG_AUDIO, "tone48": norns.home() + "/%s/tone440-48k.wav" % RIG_AUDIO,
            "long": norns.home() + "/%s/long-120s.wav" % RIG_AUDIO}


def wait_loaded(rig, slot, limit=60):
    for _ in range(limit * 4):
        seconds = rig.device.lua_value("rig.state().buffers[%d].seconds" % slot)
        loading = rig.device.lua_value("rig.state().lib.buffers.status(%d)" % slot)
        if float(seconds) > 0 and loading == "loaded":
            return float(seconds), loading
        time.sleep(0.25)
    raise rig_module.norns.RigError("buffer %d did not load" % slot)


def console_flashes(path):
    """The flash watch's report lines in a matron console capture (the
    REPL reply that waits for it can miss it; the capture holds every line)."""
    with open(path, encoding="utf-8", errors="replace") as handle:
        return [line.split("rig: flashes", 1)[1].strip() for line in handle if "rig: flashes" in line]


def saved_paths_before(rig):
    return set(line for line in rig.device.ssh("ls %s/*.wav 2>/dev/null || true" % AUDIO).splitlines() if line)


def remove_new_saves(rig, before):
    """The saves this step made, removed by name (only new *-buf<n>.wav
    files of audio/strata, never anything there before)."""
    now = set(line for line in rig.device.ssh("ls %s/*.wav 2>/dev/null || true" % AUDIO).splitlines() if line)
    made = sorted(p for p in now - before if "-buf" in p)
    for path in made:
        rig.device.ssh("rm -f -- %s" % shlex.quote(path))  # a name with a space or quote stays one name
    return made


def take_save(rig):
    """3.1: a take recorded on BUFFER (K3) from the master before its
    effects, then saved with ALT+K3: the header's flashes watched a frame
    at a time, the screen captured as the save's flash shows."""
    norns.require_window(rig, "take_save")
    out = {}
    before = saved_paths_before(rig)
    rig.listen(SECTION)
    rig.report('params:set("record_source", 2); params:set("record_duration", 4); params:set("record_feedback", 0); '
               'params:set("record_loop", 1); params:set("record_threshold", 1); params:set("record_sync", 1); '
               'rig.start_all(); rig.goto_page("BUFFER"); rig.buffer_goto(8); rig.status()', "status")
    time.sleep(2)
    out["before"] = rig.capture("take-before", SECTION)
    rig.report("rig.press(3); rig.status()", "status")
    time.sleep(1.5)
    out["recording"] = rig.capture("take-recording", SECTION)
    for _ in range(40):
        status = rig.device.lua_value("rig.state().lib.buffers.status(8)")
        if float(rig.device.lua_value("rig.state().buffers[8].seconds")) > 0 and status == "loaded":
            break
        time.sleep(0.25)
    out["take_status"] = rig.device.lua_value("rig.state().lib.buffers.status(8)")
    out["take_seconds"] = rig.device.lua_value("rig.state().buffers[8].seconds")
    rig.device.lua("rig.watch_flash(6)", wait=0.5)
    rig.report("rig.alt_press(3); rig.status()", "status")
    time.sleep(0.15)
    out["saving_shot"] = rig.capture("take-saving", SECTION)
    reply = rig.device.lua("print('rig-wait')", wait=8, until="rig: flashes")
    out["flashes"] = [line for line in reply.splitlines() if line.startswith("rig: flashes")]
    out["after_shot"] = rig.capture("take-saved", SECTION)
    out["consoles"], out["faults"] = rig.quiet(out)
    out["flashes"] = console_flashes(out["consoles"][0])
    out["saves"] = remove_new_saves(rig, before)
    for key in ("before", "recording", "saving_shot", "after_shot"):
        with open(os.path.join(out[key]["folder"], "calls.json")) as handle:
            out[key] = {"texts": [t["text"] for t in json.load(handle)["texts"]], "flagged": out[key]["flagged"]}
    rig.report("rig.stop_all(); rig.status()", "status")
    rig.save_json(SECTION, "take-save", out)
    rig.log("take and save: %s" % json.dumps({k: out[k] for k in ("take_status", "flashes", "saves")}))
    rig.verdict("3.1", *judge.take_save(out), evidence="3/take-save.json, 3/rig-take-*")
    return 0


def pitch_44k(rig):
    """3.2: a 440 Hz tone at 44.1 kHz and the same at 48 kHz, each loaded
    into buffer 7 and played by voice 1 alone (rate 1, pitch 0, its grains
    plain), recorded from Strata's output: the dominant frequency of each."""
    norns.require_window(rig, "pitch_44k")
    signals = make_signals(rig)
    out = {}
    rig.listen(SECTION)
    for key in ("tone48", "tone44"):
        rig.report('rig.stop_all(); load_buffer(7, "%s"); rig.status()' % signals[key], "status")
        out[key + "_buffer"] = wait_loaded(rig, 7)
        # voice 1 alone, every v1_ param at its default, no tape drift: the
        # grain's rate is the file's own
        rig.report('for _, p in ipairs(params.params) do if p.id and p.id:match("^v1_") and p.set_default then '
                   'p:set_default() end end; params:set("drift_amount", 0); params:set("v1_source", 8); '
                   'toggle_voice(1); rig.status()', "status")
        time.sleep(3)
        _, summary = rig.record(5, "pitch-" + key, SECTION, keep=True)
        local = os.path.join(rig.folder(SECTION), "pitch-%s.wav" % key)
        rate, channels = wavmeasure.read_wav(local)
        out[key] = {"dominant_hz": round(wavmeasure.dominant_frequency(channels[0], rate), 2),
                    "rms_db": summary["channels"][0]["rms_db"]}
        os.remove(local)
        params = {}
        for name in ("v1_grain_pitch", "v1_buf_rate", "v1_quantize", "v1_pitch_jitter", "v1_grain_size"):
            try:
                params[name] = rig.device.lua_value('params:string("%s")' % name)
            except Exception:  # noqa: BLE001 - a name this revision lacks
                params[name] = "n/a"
        out[key]["params"] = params
    rig.report("rig.stop_all(); rig.status()", "status")
    out["consoles"], out["faults"] = rig.quiet(out)
    rig.save_json(SECTION, "pitch-44k", out)
    rig.log("pitch: %s" % json.dumps({k: out[k] for k in ("tone48", "tone44")}))
    rig.verdict("3.2", *judge.pitch(out), evidence="3/pitch-44k.json")
    return 0


# K1+K3 (the save), then E2 turned every 100 ms while the slot's save is
# pending: "pending:before>after" for each turn, one line
TURNS_DURING_SAVE = (
    'clock.run(function() local S, seen = rig.state(), {} rig.alt_press(3) for i = 1, 40 do clock.sleep(0.1) '
    'local pending = #S.buffers[%d].pending_saves local before = S.buffer_page.slot '
    'rig.turn(2, before < 4 and 1 or -1) seen[#seen + 1] = pending .. ":" .. before .. ">" .. S.buffer_page.slot '
    'if pending == 0 then break end end print("rig-turns " .. table.concat(seen, " ")) end)')


def long_save(rig):
    """3.3: the long file loaded into buffer 6 (as much of it as a slot
    holds), then saved with ALT+K3: the hint row's `saving` and `saved`
    flashes and their times, and matron's answers meanwhile, measured in
    matron (the longest wait of a 10 ms clock, and E2 on BUFFER turned
    every 100 ms while the save is pending, each turn's cursor moving)."""
    norns.require_window(rig, "long_save")
    signals = make_signals(rig)
    out = {"slot_seconds": rig.device.lua_value("rig.state().performance.buffer_seconds")}
    before = saved_paths_before(rig)
    rig.listen(SECTION)
    started = time.time()
    rig.report('rig.goto_page("BUFFER"); rig.buffer_goto(6); load_buffer(6, "%s"); rig.status()' % signals["long"],
               "status")
    out["loaded"] = wait_loaded(rig, 6, limit=120)
    out["load_s"] = round(time.time() - started, 2)
    time.sleep(2)
    # in matron: the gap watch, the flash watch and E2 turned every 100 ms
    # while the save is pending (each turn's cursor before and after)
    rig.device.lua("rig.watch_gaps(4); rig.watch_flash(4)", wait=0.3)
    saved_at = time.time()
    reply = rig.device.lua(TURNS_DURING_SAVE % 6, wait=10, until="rig-turns")
    turns = re.findall(r"rig-turns (.*)", reply)
    out["e2_turns_during_save"] = turns[-1].split() if turns else None
    for _ in range(240):
        if rig.device.lua_value("#rig.state().buffers[6].pending_saves") == "0":
            break
        time.sleep(0.25)
    out["save_polled_done_s"] = round(time.time() - saved_at, 2)
    time.sleep(4)
    out["consoles"], out["faults"] = rig.quiet(out)
    out["flashes"] = console_flashes(out["consoles"][0])
    with open(out["consoles"][0], encoding="utf-8", errors="replace") as handle:
        out["gaps"] = [line.split("rig: gaps", 1)[1].strip() for line in handle if "rig: gaps" in line]
    out["saves"] = remove_new_saves(rig, before)
    rig.save_json(SECTION, "long-save", out)
    rig.log("long save: %s" % json.dumps({k: out[k] for k in ("slot_seconds", "loaded", "save_polled_done_s",
                                                                "gaps", "flashes", "e2_turns_during_save")}))
    rig.verdict("3.3", *judge.long_save(out), evidence="3/long-save.json")
    return 0


def restored(rig):
    """3.4: buffers 6 and 7 hold files; Strata reloaded: the buffers come
    back, and SETUP's status lines say how many were restored."""
    out = {"before": {slot: rig.device.lua_value("rig.state().lib.buffers.status(%d)" % slot) for slot in range(1, 9)},
           "seconds_before": {slot: rig.device.lua_value("rig.state().buffers[%d].seconds" % slot) for slot in range(1, 9)}}
    rig.listen(SECTION)
    rig.load_script()
    for _ in range(60):
        if all(float(rig.device.lua_value("rig.state().buffers[%d].seconds" % slot)) > 0 for slot in (6, 7)):
            break
        time.sleep(1)
    out["after"] = {slot: rig.device.lua_value("rig.state().lib.buffers.status(%d)" % slot) for slot in range(1, 9)}
    out["seconds_after"] = {slot: rig.device.lua_value("rig.state().buffers[%d].seconds" % slot) for slot in range(1, 9)}
    rig.report('rig.goto_page("SETUP"); rig.turn(2, 200); rig.status()', "status")
    shot = rig.capture("setup-status-lines", SECTION)
    with open(os.path.join(shot["folder"], "calls.json")) as handle:
        out["setup_texts"] = [t["text"] for t in json.load(handle)["texts"]]
    out["setup_flagged"] = shot["flagged"]
    rig.report('rig.goto_page("MAIN"); rig.status()', "status")
    out["consoles"], out["faults"] = rig.quiet(out)
    rig.save_json(SECTION, "restored", out)
    rig.log("restored: %s; SETUP: %s" % (out["after"], [t for t in out["setup_texts"] if "restor" in t]))
    rig.verdict("3.4", *judge.restored(out), evidence="3/restored.json, 3/sclang-*.txt")
    return 0


ECHO_ON = ("OSCdef(\\strataSaveBench, { |msg, time, addr| if (addr.ip == \"127.0.0.1\") { NetAddr(\"127.0.0.1\", 10111)"
           ".sendMsg('/strata/check/save/pong', msg[1], msg[2]) } }, '/strata/check/save/ping'); "
           "postln(\"rig: echo on\")")
ECHO_OFF = "OSCdef(\\strataSaveBench).free; Crone.engine.writeChunkWait = 0.001; postln(\"rig: echo off\")"


def pcm_hash(path):
    import hashlib
    import wave
    digest = hashlib.sha256()
    with wave.open(path, "rb") as handle:
        for block in iter(lambda: handle.readframes(8192), b""):
            digest.update(block)
    return digest.hexdigest()


def save_trials(rig, folder, out, pairs, counts):
    """#1276's matched pairs (save_latency's), each pair's saves taken off
    the device and hashed, into `out`."""
    take = 0
    for count in [int(c) for c in counts.split(",")]:
        for pair in range(int(pairs)):
            order = (0.001, 0.0) if pair % 2 == 0 else (0.0, 0.001)
            files = {}
            for wait in order:
                answer = rig.device.sc_value("Crone.engine.writeChunkWait = %s; Crone.engine.writeChunkWait" % wait)
                reply = rig.device.lua("save_trial(%d)" % count, wait=140, until="slot=%d " % count)
                lines = [line for line in reply.splitlines() if line.startswith(("save bench", "slot=", "osc_rtt"))]
                trial = {"writers": count, "pair": pair, "wait": float(answer), "lines": lines}
                if not any(line.startswith("save bench") for line in lines):
                    trial["problem"] = reply[-400:]
                out["trials"].append(trial)
                files[wait] = [line.split("path=")[1].split()[0].rsplit("/", 1)[1] for line in lines
                               if line.startswith("slot=") and "path=" in line]
                rig.log("#1276 writers %d pair %d wait %s: %s" % (count, pair, answer,
                        [line for line in lines if line.startswith("save bench")]))
                time.sleep(2)
            take += 1
            target = os.path.join(folder, "take-%02d" % take)
            status, text = rig.device_sh("take-saves", target, timeout=600)
            hashes = {}
            if status == 0:
                for name in sorted(os.listdir(target)):
                    hashes[name] = pcm_hash(os.path.join(target, name))
                    os.remove(os.path.join(target, name))
                os.rmdir(target)
            pair_result = {"writers": count, "pair": pair, "take_saves": text[-300:], "hashes": hashes, "match": None}
            base, cand = files.get(0.001, []), files.get(0.0, [])
            if base and len(base) == len(cand):
                pair_result["match"] = all(hashes.get(a) and hashes.get(a) == hashes.get(b) for a, b in zip(base, cand))
            out["pcm"].append(pair_result)
            rig.save_json("1276", "save-latency", out)


def save_latency(rig, pairs="5", counts="1,2,3,4"):
    """#1276 (docs/notes/engine/files.md, Measuring save latency on norns):
    the same 60 s file in slots 1-4, all seven voices playing on their
    synths, the patterns stopped, MAIN shown; for each writer count, `pairs`
    matched pairs of trials at writeChunkWait 0.001 (the baseline) and 0
    (the candidate), the order alternating; after each pair the WAVs taken
    off the device (device.sh take-saves) and each slot's PCM hashed (a
    pair's must agree)."""
    norns.require_window(rig, "save_latency")
    folder = rig.folder("1276")
    out = {"slot_seconds": rig.device.lua_value("rig.state().performance.buffer_seconds"),
           "tier": rig.device.lua_value("rig.state().performance.tier"), "trials": [], "pcm": []}
    rig.device.ssh("mkdir -p {d} && cd {d} && ( [ -f src60.wav ] || sox -n -r 48000 -c 2 -b 16 src60.wav synth 60 "
                   "sine 220:880 pinknoise remix 1,2 1,2 gain -12 )".format(d=RIG_AUDIO), timeout=120)
    src = norns.home() + "/%s/src60.wav" % RIG_AUDIO
    rig.report('rig.goto_page("MAIN"); for slot = 1, 4 do load_buffer(slot, "%s") end; rig.status()' % src, "status")
    for slot in range(1, 5):
        out.setdefault("loaded", {})[slot] = wait_loaded(rig, slot, limit=120)
    rig.report("rig.start_all(); rig.status()", "status")
    try:
        rig.device.sc(ECHO_ON, wait=1)
        rig.device.lua('save_trial = dofile(_path.code .. "strata/test/hardware/save_latency.lua")', wait=1)
        time.sleep(3)
        save_trials(rig, folder, out, pairs, counts)
    finally:
        # the bench, a writeChunkWait of 0 and save_trial outlive the step: out on every exit (#1793)
        try:
            norns.sc_confirmed(rig.device, ECHO_OFF, "rig: echo off", "the save bench's removal (section3.ECHO_OFF)")
        finally:
            rig.device.lua("save_trial = nil", wait=1)
    rig.report("rig.stop_all(); rig.status()", "status")
    rig.save_json("1276", "save-latency", out)
    return 0
