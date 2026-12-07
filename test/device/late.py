"""#1379 and #1382 on the device (`step late_load_start`, `step late_take`),
each with the timing forced and checked:

- #1379: reload over a separate muted reader so the ordinary fade leaves
  a window for the new reader's start from matron's zero report. Match that
  start to zero frames at voiceOn's handling in sclang. The audio of four
  quarter tones shows the reader's progress and exhaustion alongside the
  marked Lua samples. Each mode has a loaded control. The silent slot and
  a deliberately held engine reader are additional controls.
- #1382: a 1 s replace take of buffer 8 sent while sclang is held busy (a
  loop in its REPL) for longer than the take and its fallback, so the
  script settles the slot before the engine has even begun the take; the
  slot's state polled from the send until the take ends.

Voice 1's source and scan mode, the record params, buffer 8 (cleared
after), its peaks file, buffers.data and the scratch take are put back."""
import json
import math
import os
from contextlib import ExitStack
from pathlib import Path
import struct
import time
import uuid
import wave

import judge
import norns
import wavmeasure

SECTION = "late"
DATA = "dust/data/strata"
RIG_AUDIO = norns.RIG_AUDIO
KEPT = [(DATA, "buf8.peaks"), (DATA, "buffers.data"), ("dust/audio/strata/scratch", "buf8.wav")]
BUFFER_SOURCE = 9  # v1_source's option for buffer 8 (synth, buf 1 ... buf 8, ...)
HOLD_S, TAKE_S = 9.0, 1.0  # sclang held 9 s: past the take's 1 s and its 5 s fallback
STATE = ('(function() local S = rig.state(); local b = S.buffers[8]; return tostring(b.recording) .. " " .. '
         'S.lib.buffers.status(8) .. " " .. tostring(b.seconds) end)()')


def quiet_strata(rig, poll_s=0.25, limit_s=60):
    """The scene tour and the patterns stopped (a set's tour recalls scenes
    and its patterns start voices, which would sound in a trial), then any
    scene fade the tour had started waited out (its end sets the scene's
    discrete keys, a voice's type among them, over what a step has set):
    what ran, for unquiet_strata."""
    tour = rig.device.lua_value("rig.state().scene_sequencer_enabled == true")
    patterns = rig.device.lua_value("rig.state().lib.sequencer.play_state()")
    if tour not in ("true", "false") or patterns not in ("playing", "stopped"):
        raise norns.RigError("cannot quiet the current transport (tour %s, patterns %s)" % (tour, patterns))
    kept = {"tour": tour == "true", "patterns": patterns == "playing"}
    try:
        rig.report('params:set("scene_sequencer_enabled", 0); if rig.state().pattern_playing then pattern_toggle() end; '
                   'rig.stop_all(); rig.status()', "status")
        began = time.time()
        while rig.device.lua_value("rig.state().scene_transition_active == true") == "true" and \
                time.time() - began < limit_s:
            time.sleep(poll_s)
        rig.report("rig.stop_all(); rig.status()", "status")
    except BaseException:
        unquiet_strata(rig, kept)
        raise
    return kept


def unquiet_strata(rig, kept):
    """The tour and the patterns put back as quiet_strata found them."""
    text = ""
    if kept.get("tour"):
        text += 'params:set("scene_sequencer_enabled", 1); '
    if kept.get("patterns"):
        text += "if not rig.state().pattern_playing then pattern_clock_start() end; "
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


PROBE_RATE = 48000
PROBE_YIELD_S = 6.0  # lets jack_rec acquire its ports before the first audio mark
PROBE_RECORD_S = 17
MARK_LEVEL = 0.5  # the marked right channel peaks at 0.8; the voice uses the left channel
PROBE_SOURCE = "late-reader-signal"
PROBE_CONTROLS = {"master_density": 1, "scatter": 0}
PROBE_CONTROLS.update(("strata_lfo%d" % n, 0) for n in range(1, 7))
PROBE_CONTROLS.update(("matrix_%d" % n, 0) for n in range(1, 17))


def apply_probe_controls(rig, controls, locked):
    text = " ".join('params:set("%s", %s);' % pair for pair in controls.items())
    rig.report('%s rig.state().lib.engine_sync.set_locked(1, %s); rig.status()' % (text, locked), "status")


def probe_signal(path):
    """A 2 s mono signal with an independent position code in each quarter."""
    with wave.open(str(path), "wb") as output:
        output.setparams((1, 2, PROBE_RATE, 0, "NONE", "not compressed"))
        for hz in judge.LATE_TONES_HZ:
            output.writeframes(b"".join(struct.pack("<h", round(5000 * math.sin(math.tau * hz * frame / PROBE_RATE)))
                                       for frame in range(PROBE_RATE // 2)))


def full_window_levels(samples, rate, window_ms):
    levels, width = wavmeasure.window_levels(samples, rate, window_ms=window_ms)
    if len(samples) % width:
        # Include the last complete window if the final segment is shorter.
        levels.append(wavmeasure.passage_db(samples[-width:]))
    return levels


def wave_rows(rate, channels, wav):
    """Associate tone and RMS readings on the left with the right's impulses."""
    audio = {"wav": wav, "marks_s": [], "samples": []}
    if len(channels) != 2 or rate < 44100 or len(channels[0]) != len(channels[1]):
        return audio
    left, right = channels
    marks = [i for i, sample in enumerate(right) if sample >= MARK_LEVEL and (i == 0 or right[i - 1] < MARK_LEVEL)]
    audio["marks_s"] = [i / rate for i in marks]
    if len(marks) != len(judge.LATE_SAMPLE_S) + 1 or marks[0] < rate // 2 or marks[-1] + rate // 10 > len(left):
        return audio
    end = marks[-1] + rate // 10
    levels = full_window_levels(left[marks[1]:end], rate, judge.LATE_HELD_WINDOW_MS)
    audio.update(sample_rate_hz=rate, window_levels_db=levels)
    audio["before_db"] = wavmeasure.passage_db(left[int(marks[0] - rate * 0.25):int(marks[0] - rate * 0.05)])
    audio["pre_roll_db"] = [max(full_window_levels(channel[:marks[0]], rate, judge.LATE_PRE_ROLL_WINDOW_MS))
                            for channel in channels]
    for i, mark in enumerate(marks[1:], 1):
        samples = left[mark:mark + int(rate * 0.07)]
        level = wavmeasure.passage_db(samples)
        hz = None
        tone = None
        if level >= judge.LATE_SILENT_DB:
            hz = wavmeasure.dominant_frequency(samples, rate, size=2048, frames=1)
            tone = judge.late_tone_quarter(hz)
        audio["samples"].append([i, level, tone])
        audio.setdefault("frequencies_hz", []).append(hz)
    audio["tail_db"] = wavmeasure.passage_db(left[marks[-2]:end])
    return audio


def read_engine_trial(reply, token):
    state = {"samples": []}
    for line in reply.splitlines():
        if not line.startswith("rig-late-sc "):
            continue
        _, name, *args = line.split()
        if name == "token" and args:
            state[name] = args[0]
        elif name in ("load", "start", "sample", "held"):
            try:
                row = [float(value) for value in args]
            except ValueError:
                return {}
            if name == "sample":
                state["samples"].append(row)
            else:
                state[name] = row
    if state.get("token") != token or "rig-late-sc end" not in reply.splitlines():
        return {}
    return state


def start_trace(rig, token, kind):
    source = Path(__file__).with_name("late_start.scd").read_text(encoding="utf-8")
    compiled = norns.sc_quote(source).replace("\n", "\\n") + ".interpret"
    held, gap = ("true" if kind == trial_kind else "false" for trial_kind in ("held", "gap"))
    reply = rig.device.sc('(%s).value("%s", %s, %s)' % (compiled, token, held, gap),
                          wait=8, until="rig-late-sc armed")
    return "rig-late-sc armed" in reply.splitlines()


def start_reader(rig, token, kind, remote):
    source = Path(__file__).with_name("late_start.lua").read_text(encoding="utf-8")
    compiled = norns.lua_quote(source).replace("\n", "\\n")
    offsets = "{" + ", ".join(str(value) for value in judge.LATE_SAMPLE_S) + "}"
    args = ", ".join(norns.lua_quote(value) for value in (token, kind, remote)) + ", " + offsets
    reply = rig.device.lua("assert(load(%s))(%s); print(\"rig-late-lua armed\")" % (compiled, args),
                           wait=5, until="rig-late-lua armed")
    return "rig-late-lua armed" in reply.splitlines()


def reader_samples(rig):
    deadline = time.monotonic() + 8
    state = {}
    while time.monotonic() < deadline:
        reply = rig.device.lua_value("rig.encode_json(rig.late_reader and rig.late_reader.result or {})", wait=2)
        state = json.loads(reply)
        if len(state.get("samples", [])) == len(judge.LATE_SAMPLE_S):
            break
        time.sleep(0.2)
    return state


class LateErrors:
    """Keep cleanup independent and propagate the earliest exception after saving the evidence."""

    def __init__(self, observation):
        self.observation = observation
        self.first = None

    def remember(self, stage, operation, error, detail=None):
        if error is self.first:
            return
        if self.first is None:
            self.first = error
        key = stage + "_error"
        message = "%s: %s" % (operation, detail or repr(error))
        if not detail and error.__cause__ is not None:
            from section4 import error_detail
            message += "; caused by " + error_detail(error.__cause__)
        previous = self.observation.get(key)
        self.observation[key] = previous + "; " + message if previous else message

    def attempt(self, stage, operation, function, *args, **kwargs):
        try:
            return function(*args, **kwargs)
        except BaseException as error:
            self.remember(stage, operation, error)


def load_trial(rig, mode, kind, remote, errors=None):
    token = "late-" + mode.replace(" ", "-") + "-" + kind + "-" + uuid.uuid4().hex
    index = {"wrap": 1, "one shot": 3}[mode]
    quoted = norns.lua_quote(remote)
    rig.report('assert(rig.late_reader_slot(%s, false)); rig.stop_all(); clear_buffer(8); '
               'params:set("v1_scan_mode", %d); rig.status()' % (quoted, index), "status")
    trial = {"token": token, "mode": mode, "kind": kind, "wav": "late/" + token + ".wav"}
    if wait_status(rig, ("empty",), 10) is None:
        return dict(trial, reason="slot never read empty")
    if kind == "gap":
        # Only a slot with a live reader takes the native fade path. Voice 7
        # keeps that path in use while voice 1 remains stopped and unprimed.
        rig.report('assert(rig.late_reader_slot(%s, false)); load_buffer(8, %s); rig.status()' %
                   (quoted, quoted), "status")
        if wait_status(rig, ("loaded",), 10) is None:
            return dict(trial, reason="the muted reader's source never loaded")
        rig.report('params:set("v7_mute", 1); params:set("v7_source", %d); toggle_voice(7); rig.status()' %
                   BUFFER_SOURCE, "status")
    standalone = errors is None
    errors = errors or LateErrors(trial)
    measurement_error = None
    captured = rig.record_start(PROBE_RECORD_S, token)
    try:
        time.sleep(PROBE_YIELD_S)
        if not start_trace(rig, token, kind):
            trial["reason"] = "the sclang observer did not arm"
        elif not start_reader(rig, token, kind, remote):
            trial["reason"] = "the matron observer did not arm"
        else:
            trial["lua"] = reader_samples(rig)
            reply = rig.device.sc("~rigLateResult.()", wait=3, until="rig-late-sc end")
            trial["sc_trace"] = reply
            trial["engine"] = read_engine_trial(reply, token)
    except (norns.RigError, OSError, ValueError) as error:
        measurement_error = error
        trial["reason"] = str(error)
    except BaseException as error:
        errors.remember("action", token, error)
    finally:
        # These observers also disarm on bounded device timers when a REPL is lost.
        errors.attempt("restore", "stop matron observer", rig.device.lua,
                       "if rig.late_reader then rig.late_reader.stop(); rig.late_reader = nil end; rig.stop_all()",
                       wait=0.3)
        errors.attempt("restore", "stop sclang observer", rig.device.sc,
                       '~rigLateStop !? { ~rigLateStop.() }; ~rigLateResult = nil', wait=0.3)
        recording = errors.attempt("action", "finish " + token, rig.record_finish, captured, SECTION,
                                   keep=True, analyze=False)
    # record_finish records a confirmed local copy before removing the remote WAV.
    local = recording[0] if recording else None
    if local is None and isinstance(captured, dict):
        local = captured.get("fetched_wav")
    if local:
        try:
            rate, channels = wavmeasure.read_wav(local)
            trial["audio"] = wave_rows(rate, channels, trial["wav"])
        except (OSError, ValueError) as error:
            trial["audio_error"] = str(error)
            trial.setdefault("reason", str(error))
        except BaseException as error:
            errors.remember("action", "analyze " + token, error)
    if errors.first is not None:
        if measurement_error is not None:
            # Normally an unread sample is a trial reason and the remaining trials run.
            # When cleanup also fails the caller receives this earlier acquisition error.
            errors.remember("action", token, measurement_error)
            errors.first = measurement_error
        if standalone:
            raise errors.first
    return trial


def late_load_start(rig, modes="wrap,one shot"):
    """Run matched 2 s wrap and one-shot readings, with empty and held controls."""
    norns.require_window(rig, "late_load_start")
    import section4

    selected = modes.split(",")
    if not selected or len(set(selected)) != len(selected) or any(mode not in judge.LATE_MODES for mode in selected):
        raise norns.RigError("modes must be wrap, one shot, or wrap,one shot")
    source_name = PROBE_SOURCE + "-" + uuid.uuid4().hex + ".wav"
    out = {"schema": 3, "run": rig.this_run(), "trials": [], "source_wav": "late/" + source_name}
    remote = RIG_AUDIO + "/" + source_name

    path = norns.home() + "/" + remote
    quoted = norns.lua_quote(path)

    def finish_slot():
        token = uuid.uuid4().hex
        state = rig.report("rig.finish_file_start(8, %s, %s)" % (quoted, norns.lua_quote(token)),
                           "offset-cleanup-" + token)
        if state.get("slot") != "empty" or state.get("samples") != "true":
            raise norns.RigError("late reader cleanup incomplete; originals retained: %s" % state)

    def save_consoles():
        out["consoles"], out["faults"] = rig.quiet(out, preserve_faults=True)

    errors = LateErrors(out)
    kept = None
    with ExitStack() as cleanup:
        cleanup.callback(errors.attempt, "console", "close listeners", save_consoles)
        try:
            slot = rig.device.lua_value('(function() local slot, why = rig.late_reader_slot(%s, true); '
                                        'return slot or why end)()' % quoted)
            if slot != "8":
                out["refused"] = "late reader cannot use slot 8: %s" % slot
                raise norns.RigError(out["refused"])
            kept = section4.begin(rig, files=KEPT + [(DATA, "samples.data")])
            rig.listen(SECTION)
            signal = rig.evidence_path(SECTION, source_name)
            probe_signal(signal)
            rig.device.ssh("mkdir -p " + RIG_AUDIO)
            cleanup.callback(errors.attempt, "restore", "remove probe signal", rig.device.ssh, "rm -f -- " + remote)
            rig.device.send(signal, remote)
            try:
                controls = {name: float(value) for name, value in saved_params(rig, PROBE_CONTROLS).items()}
            except (TypeError, ValueError) as error:
                raise norns.RigError("the late reader's original controls are unread") from error
            if not all(math.isfinite(value) for value in controls.values()):
                raise norns.RigError("the late reader's original controls are not finite")
            locked = rig.device.lua_value("rig.state().locked[1] == true")
            if locked not in ("true", "false"):
                raise norns.RigError("the late reader's original voice lock is unread")
            rig.save_json(SECTION, "late-control-originals", {"locked": locked == "true", "parameters": controls},
                          run=out["run"])
            cleanup.callback(errors.attempt, "restore", "restore probe controls", apply_probe_controls, rig, controls, locked)
            apply_probe_controls(rig, PROBE_CONTROLS, "true")
            section4.voice_plain(rig, source=BUFFER_SOURCE, buf_pos=0, buf_scan=1, loop_start=0, loop_length=1,
                                 grain_spread=0, grain_size=0.025, grain_density=judge.LATE_GRAIN_DENSITY, grain_pitch=1)
            reads = [("wrap", "empty"), ("one shot", "held")]
            reads += [(mode, kind) for mode in selected for kind in ("loaded", "gap")]
            for mode, kind in reads:
                out["trials"].append(load_trial(rig, mode, kind, path, errors))
                if errors.first is not None:
                    break
        except BaseException as error:
            errors.remember("action", "acquire trials", error)
        finally:
            if kept is not None:
                try:
                    section4.end(rig, kept, finish_slot=finish_slot)
                except BaseException as error:
                    errors.remember("restore", "restore player and files", error, kept.get("cleanup_errors"))

    try:
        rig.save_json(SECTION, "late-load-start", out)
        rig.verdict("#1379", *judge.late_load_start(out), evidence="late/late-load-start.json")
    except BaseException as error:
        if errors.first is not None:
            raise errors.first from error
        raise
    if errors.first is not None:
        raise errors.first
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
    norns.require_window(rig, "late_take")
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
