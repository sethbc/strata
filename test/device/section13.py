"""Issue #6 section 13.8. Save through norns textentry, reload Strata and undo on VOICE."""
import hashlib
import json
import math
import os
from pathlib import Path
import re
import shlex
import struct
import subprocess
import wave
import time
import uuid

import judge
import kept_file
import late
import norns
import section16
import section17
import wavmeasure

SECTION = "13"
DATA = "dust/data/strata"
DRIVER = str(Path(__file__).with_name("voice_preset.lua"))
# A failed or damaged write can also create a set-aside or a temporary file.
LIBRARY = ["voices.data", "voices.data.part", "voices.data.bak"] + [
    "voices.data.bak.%d" % i for i in range(1, 10)]
# Data and peak files that a normal first run or a reload can create.
STARTUP = ("scenes.data factory.data samples.data buffers.data gestures.data io.data macros.data matrix.data "
           "sequences.data notes.data performance.data performance_active.data pset-last.txt strata.pmap").split()
STARTUP += ["buf%d.peaks" % i for i in range(1, 9)]
PHASES = ("before", "loaded", "undone")
HZ = (220, 440, 220)
CLIP_SECONDS = 1  # jack_rec parses -d in whole seconds


def finite(value):
    return isinstance(value, (float, int)) and not isinstance(value, bool) and math.isfinite(value)


def same_sound(a, b):
    """Controlspec maps can round-trip a floating point value a few ulps away."""
    if not isinstance(a, dict) or not isinstance(b, dict) or a.get("type") != b.get("type"):
        return False
    av, bv = a.get("values"), b.get("values")
    return (isinstance(av, dict) and isinstance(bv, dict) and av.keys() == bv.keys() and
            all(finite(av[k]) and finite(bv[k]) and math.isclose(av[k], bv[k], rel_tol=1e-8, abs_tol=1e-8) for k in av))


def judge_roundtrip(out):
    missing, failed = [], []
    slot, name = out.get("slot"), out.get("preset")
    if not isinstance(slot, int) or not 1 <= slot <= 64 or not isinstance(name, str) or not re.fullmatch("P[0-9A-F]{6}", name):
        return judge.NOT_YET, "No unused slot and named trial identified. " + str(out.get("error", ""))
    def matches(key, expected):
        if out.get(key) is None:
            missing.append(key)
        elif out[key] != expected:
            failed.append(key)
    for key, expected in (("empty", "%02d --" % slot), ("entry", "preset %02d name" % slot),
                          ("typed", name), ("saved", name), ("fresh", True), ("listed", "%02d %s" % (slot, name)),
                          ("restored", True)):
        matches(key, expected)
    load, undo = out.get("load_at"), out.get("undo_at")
    timely = all(finite(t) for t in (load, undo)) and 0 < undo-load <= 5
    if not timely:
        missing.append("load and undo within five device seconds")
    for phase, hz in zip(PHASES, HZ):
        state, audio = out.get(phase), out.get("audio", {}).get(phase)
        if phase == "undone" and not timely:
            continue
        if not isinstance(state, dict) or not isinstance(state.get("sound"), dict):
            missing.append(phase + " voice")
        else:
            if state.get("voice") != 1 or state.get("active") is not True or state.get("source") != 1:
                failed.append(phase + " running voice")
            freq = state["sound"].get("values", {}).get("freq")
            if not finite(freq):
                missing.append(phase + " frequency parameter")
            elif not math.isclose(freq, hz, abs_tol=1e-5):
                failed.append(phase + " frequency parameter")
        if not audio or not finite(audio.get("seconds")) or abs(audio["seconds"]-CLIP_SECONDS) > 0.05:
            missing.append(phase + " complete WAV")
        elif not (finite(audio.get("hz")) and finite(audio.get("db")) and abs(audio["hz"]-hz) <= hz*0.03 and audio["db"] > -60):
            failed.append(phase + " recorded tone")
    before, loaded, undone = (out.get(p) for p in PHASES)
    if isinstance(loaded, dict) and isinstance(loaded.get("sound"), dict):
        if not out.get("stored_sound"):
            missing.append("saved sound")
        elif not same_sound(loaded["sound"], out["stored_sound"]) or loaded.get("name") != name:
            failed.append("loaded preset contents or name")
    historical = "pre_load" not in out
    reference = before if historical else out.get("pre_load")
    if historical or not isinstance(reference, dict):
        missing.append("voice at the K3 load")
    if isinstance(reference, dict):
        if not historical:
            for key, expected in (("voice", 1), ("active", True), ("source", 1)):
                if reference.get(key) is None:
                    missing.append("K3 " + key)
                elif reference[key] != expected or (key == "active" and reference[key] is not True):
                    failed.append("K3 " + key)
        if timely and isinstance(undone, dict):
            # All four snapshots use the wave voice. Its saved and loaded
            # values can also reveal a key omitted on both sides of undo.
            known = set()
            for sound in [out.get("stored_sound")] + [
                    state.get("sound") for state in (before, loaded, reference, undone) if isinstance(state, dict)]:
                if isinstance(sound, dict) and isinstance(sound.get("values"), dict):
                    known.update(sound["values"])
            left, right = (s["sound"] if isinstance(s.get("sound"), dict) else {} for s in (reference, undone))
            for a, b in ((reference.get("name"), undone.get("name")), (left.get("type"), right.get("type"))):
                if not isinstance(a, str) or not isinstance(b, str):
                    missing.append("undo name or type")
                elif a != b:
                    failed.append("undo name or type")
            av, bv = (s["values"] if isinstance(s.get("values"), dict) else {} for s in (left, right))
            if not known:
                missing.append("undo parameters")
            for key in sorted(known):
                if not finite(av.get(key)) or not finite(bv.get(key)):
                    missing.append("undo " + key)
                elif not math.isclose(av[key], bv[key], rel_tol=1e-8, abs_tol=1e-8):
                    failed.append(("original early-snapshot undo " if historical else "undo ") + key)
    if out.get("error"):
        missing.append(out["error"])
    if failed:
        return judge.FAILED, "Mismatch: " + ", ".join(failed + missing)
    if missing:
        return judge.NOT_YET, "Unmeasured: " + ", ".join(missing)
    return judge.PASSED, "Slot %02d %s survived restart; voice 1 played 220/440/220 Hz; ALT+K2 after %.3f s." % (slot, name, undo-load)


def read(rig, expression):
    return json.loads(rig.device.lua_value("rig.encode_json(" + expression + ")"))


def install(rig):
    rig.device.lua_file(DRIVER)
    if rig.device.lua_value('type(rig.preset_probe)') != "table":
        raise norns.RigError("preset controls did not load")


def finish_clip(rig, handle, folder):
    if handle["process"].wait(timeout=10) != 0:
        raise norns.RigError("JACK recorder failed for " + handle["name"])
    path, _ = rig.record_finish(handle, folder, keep=True, analyze=False)
    return clip_summary(path)


def clip_summary(path):
    rate, channels = wavmeasure.read_wav(path)
    if rate <= 0 or len(channels) != 2 or min(map(len, channels)) < max(4, int(0.6*rate)):
        raise norns.RigError("incomplete stereo WAV " + path)
    channel = max(channels, key=lambda ch: wavmeasure.stats(ch)["rms"])
    # Require sound throughout the capture, including its tail.
    quarter = len(channel) // 4
    quietest = min(wavmeasure.stats(channel[i*quarter:(i+1)*quarter])["rms_db"] for i in range(4))
    return {"file": os.path.basename(path), "sha256": hashlib.sha256(Path(path).read_bytes()).hexdigest(), "hz": wavmeasure.dominant_frequency(channel, rate),
            "db": quietest, "seconds": len(channel)/rate}


def wait_startup(rig):
    # The startup clock clears itself when it makes its last voice decision.
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        value = rig.device.lua_value("STARTUP.clock==nil", wait=3)
        if value == "true":
            return
        if value != "false":
            raise norns.RigError("unreadable Strata startup clock")
        time.sleep(0.1)
    raise norns.RigError("Strata startup did not finish before preset preparation")


def quiet_for_preset(rig):
    wait_startup(rig)
    late.quiet_strata(rig)
    registry = rig.device.sc_value('Crone.engine.voiceTypeDefs.join(" ") ++ " END"',
                                mark="preset-defs-" + uuid.uuid4().hex + ": ").split()
    names = registry[:-1]
    if registry[-1:] != ["END"] or "strataWave" not in names or not all(re.fullmatch(r"strata\w+", name) for name in names):
        raise norns.RigError("unreadable Strata voice definitions")
    sources = set(names) | {"strataGrainRing", "strataGrainBuf"}
    began = time.monotonic()
    while time.monotonic() - began < 25:  # the previous voices keep their own release times
        if rig.device.lua_value("rig.state().lib.engine_gate.waiting()", wait=3) == "0":
            tree = section16.live_tree(rig)
            counts = section16.scoped_tree(tree.get("root"), tree.get("reply"))
            if not counts or counts.get("strataVoiceMix") != 7:
                raise norns.RigError("missing complete seven-stage Strata server tree")
            if not sources.intersection(counts):
                return {"root": tree["root"], "seconds": time.monotonic() - began, "synths": counts}
        time.sleep(0.2)
    raise norns.RigError("Strata voice or grain output did not drain before preset preparation")


def measure(rig, out, folder):
    name, slot = out["preset"], out["slot"]
    action = lambda line: section16.lua_action(rig, line)
    out["quiet_before_save"] = quiet_for_preset(rig)
    action('rig.preset_probe.prepare(440,false); rig.state().preset_trial=' + json.dumps(name) + ';')
    out.update(read(rig, 'rig.preset_probe.save(%d,"%s")' % (slot, name)))
    rig.load_script()
    install(rig)
    out["fresh"] = rig.device.lua_value("rig.state().preset_trial==nil") == "true"
    out["quiet_after_reload"] = quiet_for_preset(rig)
    action("rig.preset_probe.prepare(220,true);")
    out["listed"] = read(rig, "rig.preset_probe.list(%d)" % slot)
    out["before"] = read(rig, "rig.preset_probe.snapshot()")
    time.sleep(1)
    out["audio"] = {}
    handles = []
    def start(phase):
        clip = folder.split("-")[-1] + "-" + phase
        path = norns.RIG_AUDIO + "/" + clip + ".wav"
        rig.device.ssh("test ! -e " + shlex.quote(path) + " && test ! -L " + shlex.quote(path))
        handle = rig.record_start(CLIP_SECONDS, clip)
        handles.append(handle)
        return handle
    try:
        out["audio"]["before"] = finish_clip(rig, start("before"), folder)
        loaded = read(rig, "rig.preset_probe.apply(false)")
        out["pre_load"], out["loaded"], out["load_at"] = loaded["pre_load"], loaded["state"], loaded["at"]
        time.sleep(0.2)
        handle = start("loaded")
        # Release the UI undo before paying the SSH fetch and spectrum-analysis cost.
        try:
            handle["process"].wait(timeout=4)
        finally:
            undone = read(rig, "rig.preset_probe.apply(true)")
            out["undone"], out["undo_at"] = undone["state"], undone["at"]
        out["audio"]["loaded"] = finish_clip(rig, handle, folder)
        time.sleep(0.2)
        out["audio"]["undone"] = finish_clip(rig, start("undone"), folder)
    finally:
        for handle in handles:
            process = handle["process"]
            try:
                process.wait(timeout=25)  # remote jack_rec is also bounded by timeout
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)
            rig.device.ssh("rm -f -- " + shlex.quote(handle["remote"]))


def restore(rig, out, kept, state, original, library, ui):
    errors = []
    try:
        norns.put_back_files(rig, kept, retain_original=True, entries=[(DATA,n) for n in LIBRARY])
        if state is not None:
            rig.load_script()
            install(rig)
            wait_startup(rig)
            section16.restore_case_state(rig, state)
            section16.lua_action(rig, "local S=rig.state(); S.selected_voice=%d; "
                                 "S.lib.pages_voice.place_cursor(%d); S.main_field=%d; S.cursors.scene=%d; "
                                 "S.cursors.seq_step=%d; redraw();" %
                                 (ui["voice"], ui["cursor"], ui["main"], ui["scene"], ui["step"]))
            # File-backed slot loads complete asynchronously after a restart.
            deadline = time.monotonic() + 15
            observed = read(rig, "rig.preset_probe.ui()")
            while observed != ui and time.monotonic() < deadline:
                time.sleep(0.2)
                observed = read(rig, "rig.preset_probe.ui()")
            if read(rig, "rig.preset_probe.library()") != library or observed != ui:
                raise norns.RigError("original preset library or cursor did not return")
    except (Exception, KeyboardInterrupt) as error:
        errors.append(str(error) or type(error).__name__)
    # An unreadable Lua state must not prevent putting the disk copies back.
    # Keep the durable originals and the private PSET if any recovery is uncertain.
    try:
        norns.put_back_files(rig, kept, retain_original=True)
        if not errors:
            observed = section17.data_sums(rig)
            # Retaining restore displaces trial-created files beside their
            # live paths. Finish removes those exact manifest-owned names.
            for index, (folder, name, present) in enumerate(kept.record["files"]):
                if folder == DATA and not present:
                    _, temporary = kept_file.restore_paths(Path(), kept.record["token"], index, Path(name))
                    if temporary.name not in original:
                        observed.pop(temporary.name, None)
            if observed != original:
                raise norns.RigError("data directory differs after restoration")
            norns.put_back_files(rig, kept, retain_original=False)
            if state is not None:
                section16.remove_case_files(rig, state)
    except (Exception, KeyboardInterrupt) as error:
        errors.append(str(error) or type(error).__name__)
    out["restored"] = not errors
    if errors:
        out["restore_error"] = "; ".join(errors)


def voice_preset(rig):
    token = uuid.uuid4().hex
    folder = "13/preset-" + token
    out = {"preset": "P"+token[:6].upper(), "voice": 1, "folder": folder, "pre_load": None}
    kept = state = None
    try:
        install(rig)
        wait_startup(rig)
        library = read(rig, "rig.preset_probe.library()")
        if not isinstance(library, list) or len(library) != 64 or False not in library:
            raise norns.RigError("no confirmed empty voice preset slot")
        out["slot"] = library.index(False) + 1
        section16.lua_action(rig, 'rig.preset_probe.check_restart();')
        original_ui = read(rig, "rig.preset_probe.ui()")
        section16.lua_action(rig, 'local S=rig.state(); assert(not norns.menu.status() and not S.lib.ui_modal.top() '
                             'and not S.alt_held and not S.scene_transition_active and not S.pattern_playing '
                             'and not S.scene_sequencer_enabled and (not S.undo or util.time()>=S.undo.until_time), "finish the active UI or transport first");')
        original = section17.data_sums(rig)
        entries = {(DATA, n) for n in LIBRARY + STARTUP}
        # Startup can rewrite saved state as well as voices.data.
        # A damaged live file can be set aside on reload. Protect the bounded
        # names it may create, including backups that were originally absent.
        for filename in STARTUP:
            if filename.endswith(".data"):
                entries.update((DATA, filename + suffix) for suffix in
                               [".part", ".bak"] + [".bak.%d" % i for i in range(2, 10)])
        kept = norns.keep_files(rig, sorted(entries))
        state = section16.save_case_state(rig)
        out["recovery"] = state
        rig.save_json(folder, "recovery", {"state": state, "ui": original_ui, "library": library,
                                          "data_hashes": original, "transaction": kept.record["token"]})
        measure(rig, out, folder)
    except Exception as error:
        out["error"] = str(error)
    finally:
        try:
            if kept is not None:
                restore(rig, out, kept, state, original, library, original_ui)
        finally:
            rig.save_json(folder, "result", out)
            rig.save_json(SECTION, "voice-preset", out)
            verdict, message = judge_roundtrip(out)
            rig.verdict("13.8", verdict, message, evidence="13/voice-preset.json, "+folder+"/result.json")
    return int(verdict != judge.PASSED)


def rejudge(rig, out):
    """Re-read this run's three original WAVs and reject a missing or exchanged capture."""
    out = dict(out)
    audio = {}
    folder = out.get("folder", "")
    if re.fullmatch(r"13/preset-[a-f0-9]{32}", folder):
        name = "P" + folder.split("-")[-1][:6].upper()
        for phase in PHASES:
            expected = folder.split("-")[-1] + "-" + phase + ".wav"
            original = (out.get("audio") or {}).get(phase, {})
            if name != out.get("preset") or original.get("file") != expected:
                continue
            try:
                path = os.path.join(rig.out, folder, expected)
                if hashlib.sha256(Path(path).read_bytes()).hexdigest() != original.get("sha256"):
                    continue
                measured = clip_summary(path)
            except (OSError, ValueError, EOFError, ArithmeticError, struct.error, wave.Error, norns.RigError):
                continue
            if measured["sha256"] == original.get("sha256"):
                audio[phase] = measured
    out["audio"] = audio
    return judge_roundtrip(out)
