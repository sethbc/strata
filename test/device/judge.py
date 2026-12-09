"""Each step's verdict, computed from the evidence the step saved: every
function takes the step's JSON (as saved) and returns (verdict, what), the
text naming the figures the verdict rests on. A verdict the rig cannot
compute is typed by hand only as an override (rig.sh verdict --override).
See docs/notes/test-harness/device-rig.md (Verdicts).
"""
from collections import Counter
from functools import wraps
import math
import re
import struct
import sys

import screens
import wavmeasure

PASSED, FAILED, PROXY, NOT_YET, NOT_DONE = "PASSED", "FAILED", "PROXY", "NOT YET", "NOT DONE"

# console faults of findings already filed: named with their issue, they do
# not fail an item (the finding is counted, not reported again); any other
# fault fails it
# norns' own clock module: /home/<user>/norns/lua/core/clock.lua, or the bare name at a line's start or after
# a space; never a script's file of the same name (dust/code/strata/lib/core/clock.lua)
NORNS_CLOCK = r"(?:(?<=\s)|^)(?:/home/[^/\s]+/norns/lua/)?core/clock\.lua:62"
FILED = [
    ("#1384", re.compile(NORNS_CLOCK + r": bad argument #1 to 'resume'")),
    ("#1384", re.compile(r"metro_stop\(\): pthread_cancel\(\) failed")),
    # only when the run's engine probe saw a mix stage missing (rig.quiet
    # marks the line): any other /s_new Group not found is another bug's
    ("#1386", re.compile(r"FAILURE IN SERVER /s_new Group \d+ not found.*\[probe saw #1386\]")),
    ("#1385", re.compile(r"not loaded: the scenes in no PSET could not be kept")),
]
PROBE_SAW_1386 = "[probe saw #1386]"
# a Lua traceback's own lines only: its header, a [C] frame, a file:line
# frame or the tail-call marker; any other indented line is a fault of its own
TRACEBACK = re.compile(r"^(stack traceback:|\s*\[C\]: in |\s+\S+\.lua:\d+: in |\s+\(\.\.\.tail calls\.\.\.\))")

PITCH_TOLERANCE = 0.015  # a quarter semitone (2 ** (1 / 48) - 1 = 1.45 %); a 44.1 kHz file at 48 kHz reads 8.8 % sharp
SAVE_BOUND_S = 10.0  # "a few seconds"
GAP_BOUND_MS = 100.0  # an encoder turn waiting longer than this is felt
LONG_FILE_S = 60.0  # #6's setup: "one long (60 s or more) stereo file": 3.3 saves a slot holding that much
MIN_SAVE_TURNS = 5  # E2's turns (one every 100 ms) while the save is pending: at least half a second of turning
START_SPREAD_S = 0.5  # the first run's voices start together, not voices 1 and 2 first
DWELL_S, FADE_S = (15.0, 30.0), (4.0, 9.0)  # "about 20 s each, a fade of about 6"
NEAR_SILENT_DB = -50.0
SOUND_BOUND_S = 6.0  # "within a few seconds" of the load
PI4_CPU_BOUND = 70.0  # section 2: the seven-voice Pi 4 workload stays below about 70%
CPU_BOUND = 85.0  # section 7: norns' CPU readout (the JACK load home shows) "below about 85%"
# What the CM3 proxy is and what it leaves unproven (technique 6)
CM3_PROXY = ("PROXY: this Pi 4 on the standard tier, its four cores limited to 600 MHz, stands in for the CM3 "
             "(a Cortex-A72 at 600 MHz against the CM3's Cortex-A53 at 1.2 GHz: about the same work a second; "
             "the CM3's slower memory and smaller cache are not reproduced)")


def filed_faults(faults):
    """Faults ((file, kind, line), as rig.quiet returns them) sorted into
    the filed findings' ({issue: [lines]}) and the others (lines). A
    traceback's lines go with the error before them."""
    filed, unfiled, last = {}, [], None
    for fault in faults or []:
        line = fault[2] if isinstance(fault, (list, tuple)) else str(fault)
        if TRACEBACK.match(line) and last is not None:
            continue
        issue = next((i for i, pattern in FILED if pattern.search(line)), None)
        if issue:
            filed.setdefault(issue, []).append(line.strip())
        else:
            unfiled.append(line.strip())
        last = issue or "unfiled"
    return filed, unfiled


def console_gaps(out, windows=1, names=("matron", "sclang")):
    """What kept both REPLs from covering every action, even on older runs."""
    coverage = out.get("console_coverage")
    if not isinstance(coverage, list) or len(coverage) != windows:
        return ["console coverage unrecorded or missing a window"]
    gaps = []
    for window in coverage:
        if not isinstance(window, dict) or not all(type(window.get(k)) in (float, int)
                                                   and math.isfinite(window[k]) for k in ("start", "end")):
            gaps.append("console coverage window unread")
            continue
        if window["start"] >= window["end"]:
            gaps.append("console coverage window out of order")
        for name in names:
            if window.get(name) != "observed":
                gaps.append("%s coverage: %s" % (name, window.get(name) or "unread"))
    return gaps


def console_status(out, verdict, windows=1):
    if verdict in (PASSED, PROXY) and console_gaps(out, windows):
        return NOT_YET
    return verdict


def faults_text(faults, gaps=()):
    filed, unfiled = filed_faults(faults)
    parts = ["%s x%d (filed: `%s`)" % (issue, len(lines), lines[0][:120]) for issue, lines in sorted(filed.items())]
    parts += ["UNFILED: %s" % line[:160] for line in unfiled]
    if gaps:
        return "; ".join(list(gaps) + parts)
    return "console faults: " + ("; ".join(parts) if parts else "none")


def unfiled(faults):
    return filed_faults(faults)[1]


def flash_sequence(flashes):
    """The flash watch's lines ('seen=t:slot:text|...') as (t, slot, text)."""
    seen = []
    for line in flashes or []:
        body = line.split("seen=", 1)[-1]
        for part in body.split("|"):
            bits = part.split(":", 2)
            if len(bits) == 3:
                try:
                    seen.append((float(bits[0]), bits[1], bits[2]))
                except ValueError:
                    pass
    return seen


def saving_then_saved(flashes, slot):
    """The times the hint row showed `saving buf <slot>` and then `saved buf
    <slot>`, or None for either not seen in that order."""
    saving = saved = None
    for t, _, text in flash_sequence(flashes):
        if text == "saving_buf_%d" % slot and saving is None:
            saving = t
        if text == "saved_buf_%d" % slot and saving is not None and saved is None:
            saved = t
    return saving, saved


def transients_time(trials):
    """#6 12.3. Partial Pi 4 evidence and its clocks, alongside the outstanding CM3."""
    import section12
    return section12.row(trials)


def take_save(out, slot=8):
    """3.1: a take recorded, then saved: `saving buf <n>`, then `saved buf <n>`."""
    saving, saved = saving_then_saved(out.get("flashes"), slot)
    problems = []
    if out.get("take_status") != "loaded":
        problems.append("the take did not land (status %s)" % out.get("take_status"))
    if saving is None or saved is None:
        problems.append("the hint row's flashes were not `saving buf %d` then `saved buf %d` (seen: %s)"
                        % (slot, slot, out.get("flashes")))
    if not out.get("saves"):
        problems.append("no file was written")
    problems += ["a console fault: " + line for line in unfiled(out.get("faults"))]
    what = ("a take recorded into buffer %d (status %s, %s s), ALT+K3: the hint row showed `saving buf %d` at %s s, "
            "then `saved buf %d` at %s s (watched in matron every 1/60 s); written: %s; %s" % (
                slot, out.get("take_status"), out.get("take_seconds"), slot, saving, slot, saved,
                ", ".join(out.get("saves") or []) or "nothing", faults_text(out.get("faults"), console_gaps(out))))
    return (FAILED, "; ".join(problems) + ". " + what) if problems else (console_status(out, PASSED), what)


def pitch(out):
    """3.2: the 44.1 kHz tone plays at 440 Hz (the 48 kHz file the reference)."""
    heard = out["tone44"]["dominant_hz"]
    reference = out.get("tone48", {}).get("dominant_hz")
    off = heard / 440.0 - 1
    what = ("the 440 Hz tone made at 44.1 kHz read %.2f Hz at Strata's output (%+.2f %%), the same tone at 48 kHz "
            "%s Hz; within %.1f %% (a quarter semitone) passes: the measurement's own error is far smaller (2.9 Hz "
            "bins refined by a parabola), and a 44.1 kHz file played at 48 kHz reads 8.8 %% sharp (479 Hz); %s" % (
                heard, off * 100, reference, PITCH_TOLERANCE * 100, faults_text(out.get("faults"), console_gaps(out))))
    ok = abs(off) <= PITCH_TOLERANCE and not unfiled(out.get("faults"))
    return console_status(out, PASSED if ok else FAILED), what


def parse_turns(turns):
    """E2's turns during the save ('pending:before>after') as tuples."""
    out = []
    for turn in turns or []:
        match = re.match(r"(\d+):(\d+)>(\d+)", turn)
        if match:
            out.append(tuple(int(x) for x in match.groups()))
    return out


def long_save(out, slot=6, long_file=True):
    """3.3: the long file's save finishes in a few seconds; encoders (and
    MIDI) respond while it runs. The MIDI half is measured only when the
    step has `midi_during_save`; without it the item stays NOT YET.
    `long_file` False: a save that judges its own take's length (7.5,
    cm3_save), never the long file's (#1805)."""
    problems = []
    saving, saved = saving_then_saved(out.get("flashes"), slot)
    done = out.get("save_polled_done_s")
    if saving is None or saved is None:
        problems.append("no `saving buf %d` then `saved buf %d` flash" % (slot, slot))
    if done is None or done > SAVE_BOUND_S:
        problems.append("the save took %s s (bound %.0f s)" % (done, SAVE_BOUND_S))
    gaps = [float(m) for m in re.findall(r"max_ms=([\d.]+)", " ".join(out.get("gaps") or []))]
    if not gaps or max(gaps) > GAP_BOUND_MS:
        problems.append("matron's longest wait %s ms (bound %.0f ms)" % (max(gaps) if gaps else None, GAP_BOUND_MS))
    turns = parse_turns(out.get("e2_turns_during_save"))
    pending = [t for t in turns if t[0] > 0]
    stuck = [t for t in pending if t[1] == t[2]]
    if stuck:
        problems.append("E2's turns while the save was pending: %d, %d did not move the cursor" % (len(pending), len(stuck)))
    midi = out.get("midi_during_save")
    if midi is not None and (not midi.get("sent") or midi.get("answered") != midi.get("sent")):
        problems.append("MIDI during the save: %s of %s answered" % (midi.get("answered"), midi.get("sent")))
    problems += ["a console fault: " + line for line in unfiled(out.get("faults"))]
    owed = []
    held = (out.get("loaded") or [None])[0]
    if not long_file:
        pass
    elif held is None:
        owed.append("the slot's length not read")
    elif float(held) < LONG_FILE_S:
        owed.append("the slot held %g s of the long file (%g s or more needed)" % (float(held), LONG_FILE_S))
    if len(pending) < MIN_SAVE_TURNS:
        owed.append("%d turns while the save ran (%d needed)" % (len(pending), MIN_SAVE_TURNS))
    what = ("the save: `saving buf %d` at %s s, `saved buf %d` at %s s, done (polled) %s s after ALT+K3 (bound %.0f s); "
            "matron's longest wait during it %s ms (bound %.0f ms); E2 turned every 100 ms while pending: %d turns, "
            "%d moved the cursor; %s; %s" % (
                slot, saving, slot, saved, done, SAVE_BOUND_S, max(gaps) if gaps else None, GAP_BOUND_MS,
                len(pending), len(pending) - len(stuck),
                ("MIDI: %s of %s notes answered during the save" % (midi.get("answered"), midi.get("sent")))
                if midi is not None else "MIDI during the save not measured",
                faults_text(out.get("faults"), console_gaps(out))))
    if problems:
        return FAILED, "; ".join(problems) + ". " + what
    if owed:
        return NOT_YET, "not yet: " + "; ".join(owed) + ". " + what
    return console_status(out, PASSED if midi is not None else NOT_YET), what


def restored(out):
    """3.4: the buffers come back after a reload, and SETUP says how many."""
    seconds = {str(s): v for s, v in (out.get("seconds_after") or {}).items()}
    loaded_before = sorted(str(s) for s, v in out["before"].items() if v == "loaded")
    loaded_after = sorted(str(s) for s, v in out["after"].items() if v == "loaded")
    lines = [t for t in out.get("setup_texts") or [] if re.match(r"buffers: \d+ restored", t)]
    said = int(re.match(r"buffers: (\d+)", lines[0]).group(1)) if lines else None
    before_seconds = {str(s): v for s, v in (out.get("seconds_before") or {}).items()}
    problems = []
    if loaded_after != loaded_before:
        problems.append("loaded before %s, after %s" % (loaded_before, loaded_after))
    if said != len(loaded_before):
        problems.append("SETUP said %s restored, %d were loaded" % (said, len(loaded_before)))
    hollow, unread = [], []
    for slot in loaded_before:
        try:
            prior, current = before_seconds.get(slot), seconds.get(slot)
            if type(prior) is bool:
                raise ValueError()
            prior = float(prior)
            if not math.isfinite(prior):
                raise ValueError()
            if prior <= 0:
                hollow.append(slot)
                continue
            if type(current) is bool:
                raise ValueError()
            current = float(current)
            if not math.isfinite(current):
                raise ValueError()
        except (TypeError, ValueError, OverflowError):
            unread.append(slot)
            continue
        if slot in loaded_after and (current <= 0 or abs(current - prior) > 0.01):
            problems.append("buffer %s came back %s s long, %s s before" % (slot, seconds[slot], before_seconds[slot]))
    problems += ["a console fault: " + line for line in unfiled(out.get("faults"))]
    filed, _ = filed_faults(out.get("faults"))
    notes = []
    if "#1386" in filed:
        notes.append("its scan also found `%s` in sclang's console, where #1386 begins (a voice's mix stage missing "
                     "after the engine load): the buffers came back; the missing stage is #1386's" % filed["#1386"][0])
    if "#1384" in filed:
        notes.append("the reload printed #1384's errors (the clock resume and metro lines)")
    what = ("Strata reloaded with buffers %s holding audio: after the reload %s came back (lengths %s), and SETUP "
            "showed `%s`; %s%s" % (
                ", ".join(loaded_before), ", ".join(loaded_after),
                ", ".join("%s: %s s" % (s, seconds.get(s)) for s in loaded_after),
                lines[0] if lines else "no buffers line", faults_text(out.get("faults"), console_gaps(out)),
                ("; " + "; ".join(notes)) if notes else ""))
    if problems:
        return FAILED, "; ".join(problems) + ". " + what
    # #1407: a reload with nothing to restore checks nothing; the step sets up buffers 6 and 7
    if not ("6" in loaded_before and "7" in loaded_before):
        return NOT_DONE, "buffers 6 and 7 were not both loaded before the reload, so nothing was shown restored; " + what
    if not before_seconds:
        return NOT_DONE, "the lengths before the reload were not recorded (rerun `step restored`); " + what
    if hollow:
        return NOT_DONE, ("buffer %s held 0 s before the reload, so no audio was shown restored (a slot must hold "
                          "more than 0 s; rerun `step restored`); " % ", ".join(hollow)) + what
    if unread:
        return NOT_DONE, "lengths not read for buffers %s (rerun `step restored`); " % ", ".join(unread) + what
    return console_status(out, PASSED), what


def is_tour(landings):
    """Whether the landings begin with the six scenes in order and the first again."""
    return list(landings[:7]) == [1, 2, 3, 4, 5, 6, 1]


def change_faults(near):
    """Clicks, dropouts and exact-zero runs found within a second of each
    scene change, on Strata's output: [(t, kind, count)]."""
    found = []
    for change in near or []:
        for kind in ("clicks", "dropouts", "zero_runs"):
            count = sum(len(c) for c in change.get(kind) or [])
            if count:
                found.append((change.get("t"), kind, count))
    return found


SCENE_VOICES = 7  # a scene's voices, Strata's NUM_VOICES: `first_scene_active` holds one flag a voice


def first_scene_voices(report):
    """The voices tide's first scene ran: each voice running (`running`, a
    "1" a voice, voice 1 first) at a poll on scene 1, not fading, from its
    first such poll until the tour leaves it; None when no such poll was
    read (#1801)."""
    polls = report.get("polls")
    voices, seen = set(), False
    for poll in polls if isinstance(polls, list) else []:
        if not isinstance(poll, dict) or "scene" not in poll:
            continue
        on_first = str(poll.get("scene")) == "1" and poll.get("fading") == "false"
        if not on_first:
            if seen:
                break
            continue
        running = poll.get("running")
        if isinstance(running, str) and re.fullmatch(r"[01]+", running):
            seen = True
            voices |= {index + 1 for index, flag in enumerate(running) if flag == "1"}
    return voices if seen else None


def voice_order(report):
    """17.1's voice order (#1801): (problems, unread, text). The voices of
    the first scene must all start within START_SPREAD_S of each other: a
    voice whose first voiceOn falls outside the starts' window but before
    the first scene can have ended (DWELL_S[0]: the tour's shortest dwell)
    started late, and a voice the first scene ran with no start in the
    window did not start with the others. The voices the first scene runs
    are the installed first-run set's scene 1 (`first_scene_active`, read
    off the device) and every voice polled running on it. An order not
    read (`starts` None, or no spread), no such set read or no poll of the
    first scene's voices is a check not made."""
    starts = report.get("starts")
    if not isinstance(starts, dict) or not late_number(starts.get("spread_s")) \
            or not isinstance(starts.get("order"), list):
        return [], ["the voice order not read (no `rig-voiceon` line in sclang's console)"], "voice order not read"

    def pairs(rows):
        return [(row[0], row[1]) for row in rows if isinstance(row, (list, tuple)) and len(row) == 2
                and type(row[0]) is int and late_number(row[1])]
    problems, unread = [], []
    window = starts.get("window_s") if late_number(starts.get("window_s")) else None
    started = {voice for voice, _ in pairs(starts["order"])}
    late = [(voice, at) for voice, at in pairs(starts.get("later") or []) if at <= DWELL_S[0]]
    if starts["spread_s"] > START_SPREAD_S:
        problems.append("the voices' first starts spread over %.2f s: %s" % (starts["spread_s"], starts["order"]))
    if late:
        problems.append("voice%s %s started %s s after the first (outside the %s s window): not with the others" % (
            "s" if len(late) > 1 else "", ", ".join(str(v) for v, _ in late),
            "/".join(sorted({"%.1f" % at for _, at in late})), "%g" % window if window else "start"))
    recorded = report.get("first_scene_active")
    listed = ({index + 1 for index, flag in enumerate(recorded) if flag == "1"}
              if isinstance(recorded, str) and re.fullmatch(r"[01]{%d}" % SCENE_VOICES, recorded) else None)
    if listed is None:
        unread.append("the voices the first scene runs not read from the installed set (`first_scene_active` %r)"
                      % (recorded,))
    polled = first_scene_voices(report)
    if polled is None:
        unread.append("the voices the first scene runs not read (no poll of scene 1's running voices)")
    expected = (listed or set()) | (polled or set())
    if listed is not None or polled is not None:
        missing = sorted(expected - started - {voice for voice, _ in late})
        if missing:
            problems.append("voice%s %s of the first scene did not start within %s s of the first" % (
                "s" if len(missing) > 1 else "", ", ".join(str(v) for v in missing),
                "%g" % window if window else "the window"))
    text = "voices' first starts %s (spread %.2f s)%s" % (
        starts["order"], starts["spread_s"],
        "; later: %s" % starts.get("later") if starts.get("later") else "")
    return problems, unread, text


def first_run(report):
    """17.1: the first run. Measured: the start's time, the voice order
    (`starts`: each voice's first voiceOn, against the voices the first
    scene runs, `voice_order`), the header, `seq` on, the tour's scenes,
    dwell and fades, clicks, dropouts and zero runs at each change, the
    consoles. Not measured: a voice drifting at a change, so a pass of all
    the rest is PROXY; a measured part not read is NOT YET."""
    problems = []
    if report.get("sound_s") is None or report["sound_s"] > SOUND_BOUND_S:
        problems.append("sound %s s after the load (bound %.0f s)" % (report.get("sound_s"), SOUND_BOUND_S))
    if "tide" not in (report.get("header_texts") or []):
        problems.append("the header did not show tide")
    texts = " ".join(report.get("scenes_texts") or [])
    if "seq on" not in texts and not ("seq" in texts and "on" in (report.get("scenes_texts") or [])):
        problems.append("SCENES did not show seq on")
    if not is_tour(report.get("landings") or []):
        problems.append("the tour landed on %s, not the six scenes and back to the first" % report.get("landings"))
    dwell = (report.get("dwell_s") or [])[:6]
    fades = (report.get("fades_s") or [])[:7]
    if not dwell or any(not DWELL_S[0] <= d <= DWELL_S[1] for d in dwell):
        problems.append("dwell %s s (about 20 expected)" % dwell)
    if not fades or any(not FADE_S[0] <= f <= FADE_S[1] for f in fades):
        problems.append("fades %s s (about 6 expected)" % fades)
    near = change_faults(report.get("near_changes"))
    if near:
        problems.append("at the changes: %s" % ", ".join("%s at %s s (%d)" % (k, t, n) for t, k, n in near))
    order_problems, unread, order_text = voice_order(report)
    problems += order_problems
    problems += ["a console fault: " + line for line in unfiled(report.get("console_faults"))]
    what = ("init %s s after the load, sound %s s; header tide, SCENES seq on; landings %s, dwell %s s, fades %s s; "
            "no click, dropout or zero run within a second of any of %d changes; %s; %s; not measured: a voice "
            "drifting at a change" % (
                report.get("init_s"), report.get("sound_s"), report.get("landings"), dwell, fades,
                len(report.get("near_changes") or []), order_text,
                faults_text(report.get("console_faults"), console_gaps(report))))
    if problems:
        return FAILED, "; ".join(problems) + ". " + what
    if unread:
        return NOT_YET, "%s (rerun `step first_run`). %s" % ("; ".join(unread), what)
    return console_status(report, PROXY), what


# a set's load, in matron's console: lib/scenes.lua's line for the set's scenes file
SET_SCENES_LINE = re.compile(r"scenes loaded from \S*/factory/(\w+)/set\.scenes\.data")


def loaded_sets(lines):
    """The factory sets whose scenes loaded, in order, from matron's
    console lines."""
    return [found.group(1) for found in (SET_SCENES_LINE.search(line) for line in lines) if found]


def observed_set_loads(out, loaded):
    # The factory's first action is the load. A later reload or second
    # installation has a separate observation and cannot prove this one.
    windows = out.get("console_coverage")
    if isinstance(windows, list) and not console_gaps({"console_coverage": windows[:1]}, names=("matron",)):
        return loaded
    return None


def set_shown_loaded(key, loaded, ends_on, first_scene_name):
    """#1409: whether set `key` was shown loaded: the last set whose scenes
    loaded is `key`, and the scene it ends on bears the name of `key`'s own
    first scene (read from its file). Returns (problems, unmeasured): a
    part with nothing to read (`loaded` None: matron's console not saved;
    the name not read, or evidence older than it) is a check not made,
    never a problem."""
    problems, unmeasured = [], []
    if loaded is None:
        unmeasured.append("the set load was not observed throughout in matron's console")
    elif not loaded or loaded[-1] != key:
        problems.append("no load of %s in matron's console (sets loaded: %s)" % (key, loaded or "none"))
    name = (ends_on or {}).get("name")
    if not first_scene_name:
        unmeasured.append("its own first scene's name not read")
    elif re.sub(r"\s", "_", name or "") != re.sub(r"\s", "_", first_scene_name):  # the report writes a space as "_"
        problems.append("ended on scene %r, not its first scene %r" % (name, first_scene_name))
    return problems, unmeasured


def tour_stop(out):
    """17.2: seq turned off mid-dwell keeps the scene; cuts ends on its
    first scene; a reload loads no set."""
    problems = []
    before, stopped = out.get("before") or {}, out.get("stopped") or {}
    if before.get("fading") != "false" or stopped.get("fading") != "false":
        problems.append("a fade was running at the turn (before %s, after %s): not a mid-dwell stop"
                        % (before.get("fading"), stopped.get("fading")))
    if before.get("scene") != stopped.get("scene"):
        problems.append("the scene moved at the turn: %s to %s" % (before.get("scene"), stopped.get("scene")))
    held = out.get("held_40s") or []
    if not held or any(s != before.get("scene") for s in held):
        problems.append("the scene did not hold: %s" % sorted(set(held)))
    if str(out.get("seq_param")) not in ("0", "0.0"):
        problems.append("seq param %s after the turn" % out.get("seq_param"))
    after = out.get("after_load_scene") or {}
    if after.get("scene") != "1":
        problems.append("cuts ended on scene %s" % after.get("scene"))
    loaded = observed_set_loads(out, out.get("loaded_sets"))
    shown, unmeasured = set_shown_loaded("cuts", loaded, after, out.get("first_scene_name"))
    problems += ["cuts: " + p for p in shown]
    if (out.get("reload_status") or {}).get("first_run") != "none" or out.get("reload_factory_lines"):
        problems.append("the reload: first run %s, factory lines %s" % ((out.get("reload_status") or {}).get("first_run"),
                                                                          out.get("reload_factory_lines")))
    faults = (out.get("faults_load") or []) + (out.get("faults_reload") or [])
    problems += ["a console fault: " + line for line in unfiled(faults)]
    what = ("seq turned off on SCENES (E3 left) %s s into scene %s's dwell (fading false before and after): scene %s "
            "held for %d polls a second; the SETUP load ended on scene %s; a reload: first run %s, "
            "%d factory lines captured; %s" % (
                out.get("into_dwell_s"), before.get("scene"), stopped.get("scene"), len(held), after.get("scene"),
                (out.get("reload_status") or {}).get("first_run"), len(out.get("reload_factory_lines") or []),
                faults_text(faults, console_gaps(out, 2))))
    if problems:
        return FAILED, "; ".join(problems) + ". " + what
    if unmeasured:
        return NOT_YET, "cuts: %s (rerun `step tour_stop`). %s" % ("; ".join(unmeasured), what)
    return console_status(out, PASSED, 2), what


def restore(out):
    """17.3: restore puts the data folder back as it was before set-aside
    (every file's checksum), removes the kept folder; Strata starts on it."""
    problems = []
    before, after = out.get("sums_set_aside"), out.get("sums_restored")
    if not before or after is None:
        changed = []  # nothing to compare: a check not made (below), never a failure
    else:
        changed = sorted(k for k in set(before) | set(after or {}) if before.get(k) != (after or {}).get(k))
        if changed:
            problems.append("files differ from before set-aside: %s" % ", ".join(changed[:10]))
    kept = out.get("kept_left")
    if isinstance(kept, list) and kept:
        problems.append("kept folders left: %s" % out["kept_left"])
    first_run = (out.get("status") or {}).get("first_run")
    if first_run is not None and first_run != "none":
        problems.append("Strata ran a first run after the restore (%s)" % first_run)
    what = "kept folders: %s; files before set-aside: %d; changed: %s; first run: %s" % (
        ("none" if not kept else kept) if isinstance(kept, list) else "unread", len(before or {}),
        changed if before and after is not None else "unread", first_run)
    if problems:
        return FAILED, "; ".join(problems) + ". " + what
    if not isinstance(kept, list):
        return NOT_YET, "kept folder directory not read (rerun `step restore`); " + what
    if not before:
        return NOT_YET, ("no checksums of the data folder from before set-aside, so nothing compared (rerun "
                         "`step first_run`, which takes them, then `step restore`). " + what)
    if after is None:
        return NOT_YET, "no checksums of the data folder after the restore, so nothing compared (rerun `step restore`). " + what
    if first_run is None:
        return NOT_YET, "Strata's status after the restore not read (rerun `step restore`). " + what
    return PASSED, what


def recorder_window(reads):
    """The recorder's own xruns (phase 1's edge xruns): reads of
    (seconds from the start or the stop, xruns since the last read, phase:
    idle before it, start (each second of its first 30 s), middle (every
    10 s), stop (each second of the 30 s after it)). The edges are the last
    read with xruns in the start and stop phases; edge_s the larger, the
    window inside which consoles.attribute_xruns charges the recorder."""
    def last(phase):
        return max([t for t, xruns, p in reads if p == phase and xruns > 0] or [0])

    def total(phase):
        return sum(xruns for _, xruns, p in reads if p == phase)
    out = {"start_edge_s": last("start"), "stop_edge_s": last("stop"), "start_xruns": total("start"),
           "stop_xruns": total("stop"), "middle_xruns": total("middle"), "idle_xruns": total("idle"),
           "middle_s": max([t for t, _, p in reads if p == "middle"] or [0]) - min(
               [t for t, _, p in reads if p == "middle"] or [0]),
           "idle_s": max([t for t, _, p in reads if p == "idle"] or [0])}
    out["edge_s"] = max(out["start_edge_s"], out["stop_edge_s"])
    return out


def consistent_counts(counts):
    """A count pair is evidence only for the sends it can account for.
    Older totals-only evidence predates the per-command snapshots."""
    if not isinstance(counts, dict):
        return False
    sent, received = counts.get("lua_sent"), counts.get("sclang_received")
    if type(sent) is not int or type(received) is not int or not 0 <= received <= sent:
        return False
    if "lua_names" not in counts and "sclang_names" not in counts:
        return True
    lua, sc = counts.get("lua_names"), counts.get("sclang_names")
    for names, total in ((lua, sent), (sc, received)):
        if not isinstance(names, dict) or any(type(n) is not int or n < 0 for n in names.values()):
            return False
        if sum(names.values()) != total:
            return False
    return all(n <= lua.get(name, 0) for name, n in sc.items())


def with_counts(what, counts):
    """A verdict's text in a step that loads a set or switches sources,
    with that step's in-band counts (#1391: commands lost under bursts),
    whatever the verdict: a loss is #1391's, named without claiming the
    verdict comes from it (the counts cannot say); none lost says so.
    Returns (text, lost)."""
    if not consistent_counts(counts):
        return "in-band counts unread (not known whether #1391); " + what, False
    sent, received = counts["lua_sent"], counts["sclang_received"]
    if received < sent:
        return ("#1391: %d of %d engine commands lost in this step (whether this verdict comes from them is not "
                "shown). %s" % (sent - received, sent, what)), True
    return "%s. In-band counts: %d of %d engine commands received in this step: none lost (not #1391)" % (
        what, received, sent), False


# A failure measured only on the CM3's stand-in (technique 6) reads so, and
# RESULTS.md counts it apart: never a failure of a real device
UNDER_PROXY = "fails under the proxy"
# What 17.6 and 17.7 ask that the rig does not measure yet
EACH_SET_OWED = {
    "17.6": "owed: #1350's listen (the Karplus voice beside a wave and an FM voice at the same amp, mirror's "
            "loopback and trail, halo), which the meter stands in for only as #1350's figures",
    "17.7": "owed: at each chord change the held notes moving with a fresh accent and no tail under them on both "
            "tiers, and on the CM3 the patterns restarted within a few seconds cutting the old chord's tails",
}
PEAK_CEILING_DB = -0.4  # \strataMaster's Limiter at 0.95 (-0.45 dB), with the 16-bit file's rounding
EACH_SET_KEYS = ("tide", "cuts", "mirror", "chime")  # the factory sets 17.4 loads on each tier (section17.each_set)


def scene_problems(sound):
    out = []
    if max(sound.get("peak_db") or [-200]) > PEAK_CEILING_DB:
        out.append("a peak of %s dB, over the master limiter's 0.95 ceiling (not the music's)" % sound.get("peak_db"))
    if sound.get("silent") or max(sound.get("rms_db") or [-200]) < NEAR_SILENT_DB:
        out.append("near silent (%s dB)" % sound.get("rms_db"))
    if any(sound.get("flat_tops") or []):
        out.append("flat tops at the limiter %s" % sound.get("flat_tops"))
    if any(sound.get("zero_runs") or []):
        out.append("exact-zero runs %s" % sound.get("zero_runs"))
    if any(sound.get("dropouts") or []):
        out.append("dropouts %s" % sound.get("dropouts"))
    return out


def each_set(outs):
    """17.4, 17.6 and 17.7 from each tier's each-set evidence ({tier: out};
    the tiers 'Pi 4' and 'CM3 proxy'). One tier: NOT YET with its figures;
    both: 17.4 PROXY (the CM3 by its proxy), 17.6 and 17.7 PROXY (the
    meter for the ear); any fault measured: FAILED."""
    items = {"17.4": [], "17.6": [], "17.7": []}
    figures = {"17.4": [], "17.6": [], "17.7": []}
    unmeasured = {"17.4": [], "17.6": [], "17.7": []}  # a check not made: NOT YET, never a pass or a failure
    for tier, out in outs.items():
        for key, entry in out.items():
            faults = (entry.get("faults") or []) + (entry.get("second_faults") or [])
            gaps = console_gaps(entry, 2 if key == "cuts" else 1)
            unmeasured["17.4"] += ["%s %s: %s" % (tier, key, gap) for gap in gaps]
            items["17.4"] += ["%s %s: a console fault: %s" % (tier, key, line) for line in unfiled(faults)]
            if (entry.get("ends_on") or {}).get("scene") != "1":
                items["17.4"].append("%s %s ended on scene %s" % (tier, key, (entry.get("ends_on") or {}).get("scene")))
            # a field the evidence lacks (older than the rule that reads it, or not read) is a check not made
            loaded = loaded_sets(entry["console"]) if "console" in entry else None
            shown, unread = set_shown_loaded(key, observed_set_loads(entry, loaded),
                                             entry.get("ends_on"), entry.get("first_scene_name"))
            items["17.4"] += ["%s %s: %s" % (tier, key, problem) for problem in shown]
            unmeasured["17.4"] += ["%s %s: %s" % (tier, key, part) for part in unread]
            if "patterns_on" not in entry:
                unmeasured["17.4"].append("%s %s: the patterns' start not read" % (tier, key))
            elif entry.get("patterns_on") != "true":
                items["17.4"].append("%s %s: K2 on SEQ did not start the patterns" % (tier, key))
            if key == "cuts" and "second_copied_nothing" not in (entry.get("install") or {}):
                unmeasured["17.4"].append("%s cuts: the second load's copies not read" % tier)
            elif key == "cuts" and not entry["install"]["second_copied_nothing"]:
                items["17.4"].append("%s cuts: the second load copied samples again" % tier)
            if "CM3" in tier and key == "mirror" and entry.get("freeze_modes_hold") is False:
                items["17.4"].append("%s mirror: a spectral freeze mode did not hold as hold" % tier)
            if "CM3" in tier and ("tier" not in entry or "cpu_limited" not in entry):
                unmeasured["17.4"].append("%s %s: whether the proxy held not read" % (tier, key))
            elif "CM3" in tier and (entry.get("tier") != "standard" or not entry.get("cpu_limited")):
                items["17.4"].append("%s %s: the proxy did not hold (tier %s, CPU limited %s)" % (
                    tier, key, entry.get("tier"), entry.get("cpu_limited")))
            if "CM3" in tier:
                reading = entry.get("refused")
                refusals = ([line for line in reading if isinstance(line, str) and line.strip()]
                            if isinstance(reading, list) else [])
                if refusals:
                    items["17.4"].append("%s %s: refused %s" % (tier, key, refusals))
                elif reading != []:
                    unmeasured["17.4"].append("%s %s: load refusals not read" % (tier, key))
            scenes = entry.get("scenes")
            still_by_slot = {str(slot): sound for slot, sound in (entry.get("still") or {}).items()}
            if not isinstance(scenes, list) or not scenes:
                unmeasured["17.4"].append("%s %s: populated scenes unread" % (tier, key))
            else:
                for slot in scenes:
                    heard = still_by_slot.get(str(slot))
                    if not isinstance(heard, dict) or type(heard.get("silent")) is not bool:
                        unmeasured["17.4"].append("%s %s scene %s: stopped-pattern silence unread" % (tier, key, slot))
                        continue
                    capture = heard.get("capture")
                    if (not isinstance(capture, list) or len(capture) != 2 or
                            not all(isinstance(row, dict) and str(row.get("scene")) == str(slot)
                                    and row.get("patterns") == "false" for row in capture)):
                        unmeasured["17.4"].append("%s %s scene %s: stopped-pattern recall unconfirmed" % (tier, key, slot))
                    elif heard["silent"]:
                        items["17.4"].append("%s %s scene %s silent when recalled" % (tier, key, slot))
            for slot, sound in still_by_slot.items():
                if not isinstance(sound, dict):
                    continue
                items["17.6"] += ["%s %s scene %s: %s" % (tier, key, slot, p) for p in scene_problems(sound)]
            for slot, sound in (entry.get("steps") or {}).items():
                items["17.7"] += ["%s %s scene %s with steps: %s" % (tier, key, slot, p) for p in scene_problems(sound)]
            still = [s for s in still_by_slot.values() if isinstance(s, dict)]
            steps = list((entry.get("steps") or {}).values())
            figures["17.4"].append("%s %s: ends on %s, scenes %s, %s" % (
                tier, key, (entry.get("ends_on") or {}).get("scene"), entry.get("scenes"), faults_text(faults, gaps)))
            rms = [x for s in still for x in s.get("rms_db") or []]
            peaks = [x for s in still for x in s.get("peak_db") or []]
            if rms and peaks:
                figures["17.6"].append("%s %s: RMS %.1f to %.1f dB, peak at most %.1f dB" % (
                    tier, key, min(rms), max(rms), max(peaks)))
            step_peaks = [x for s in steps for x in s.get("peak_db") or []]
            if step_peaks:
                figures["17.7"].append("%s %s with steps: peak at most %.1f dB, clicks %s" % (
                    tier, key, max(step_peaks), [sum(s.get("clicks") or []) for s in steps]))
        if "CM3" in tier and "mirror" in out and "freeze_modes_hold" not in out["mirror"]:
            unmeasured["17.4"].append("%s mirror: the spectral freeze modes not measured" % tier)
        unmeasured["17.4"] += ["%s %s: not measured" % (tier, key) for key in EACH_SET_KEYS if key not in out]
    tiers = sorted(outs)
    both = any("Pi 4" in t for t in tiers) and any("CM3" in t for t in tiers)
    verdicts = {}
    for item in items:
        what = "%s; %s" % ("; ".join(figures[item]), "both tiers" if both else "tiers measured: %s (the CM3 half owed)"
                           % ", ".join(tiers))
        owed = EACH_SET_OWED.get(item)
        if owed:
            what += "; " + owed
        device = [p for p in items[item] if not p.startswith("CM3")]
        if device or (items[item] and not owed):
            verdicts[item] = (FAILED, "; ".join(items[item]) + ". " + what)
        elif items[item]:
            # measured only on the stand-in: the 600 MHz proxy's xruns make full-scale samples and dropouts
            verdicts[item] = (FAILED, "%s: %s. %s" % (UNDER_PROXY, "; ".join(items[item]), what))
        elif unmeasured[item]:
            verdicts[item] = (NOT_YET, "%s (rerun `step each_set` on each tier). %s" % (
                "; ".join(unmeasured[item]), what))
        else:
            verdicts[item] = ((NOT_YET if owed or not both else PROXY), what)
    return verdicts


def recording_observed(event):
    """The collector keeps the engine states for the new recording in order."""
    take = event.get("take") or {}
    number, states = take.get("number"), take.get("states") or []
    return (event.get("event") == "recording" and type(number) is int and number > 0
            and states[-2:] == ["recording", "ended"])


def event_text(event):
    sent, received = event.get("lua_sent"), event.get("sclang_received")
    label = event["event"]
    if label == "recording":
        label = "recording (start and end observed)" if recording_observed(event) else "recording attempt"
    rise = event.get("df20_rise")
    text = "%s: DF20 %s" % (label, "+%s" % rise if rise is not None else "unread")
    if sent is not None and received is not None:
        text += ", engine commands %d of %d received" % (received, sent)
        if received < sent:
            text += " (%d lost)" % (sent - received)
    return text


def lost_replies(counts, synced_lines, norns_needed=("Pi 4", "factory norns"), events=None):
    """17.8: each norns' dropped datagrams on sclang's (DF20) and scsynth's
    (DF16) sockets; any DF20 drop fails it (#1387), with the no-/synced
    lines and, when measured, each event's drops and the engine commands
    Lua sent against those sclang received in it."""
    ports = ("DF16", "DF20")
    measured = {name: {port: number for port, number in (reading or {}).items()
                       if port in ports and type(number) is int and number >= 0}
                for name, reading in counts.items()}
    text = "; ".join("%s: %s" % (name, ", ".join("%s %s" % (port, reading.get(port, "unread"))
                                                for port in ports)) for name, reading in measured.items())
    lines = "; ".join(synced_lines[:6]) if synced_lines else "no `no /synced` line"
    if events:
        lines += "; by event: " + "; ".join(event_text(e) for e in events)
    if any(reading.get("DF20", 0) > 0 for reading in measured.values()):
        return FAILED, "#1387: sclang's socket dropped datagrams. %s; %s" % (text, lines)
    missing = ["%s %s" % (name, port) for name in norns_needed for port in ports
               if port not in measured.get(name, {})]
    missing.append("board-bound loads, saves, freezes, scene changes and a recording's start and end")
    return NOT_YET, "%s; %s; owed: %s" % (text, lines, ", ".join(missing))


SESSION_BOARDS = ("Pi 4", "factory norns")
SESSION_EVENTS = ("buffer load", "buffer save", "recording", "freezes", "scene changes")


def socket_board(source):
    model = source.get("model") or ""
    if model.startswith("Raspberry Pi 4 Model B"):
        return "Pi 4"
    if model.startswith("Raspberry Pi Compute Module 3"):
        return "factory norns"
    return "unidentified board"


def socket_source(source):
    return (isinstance(source, dict)
            and isinstance(source.get("commit"), str) and isinstance(source.get("boot"), str)
            and re.fullmatch(r"[0-9a-f]{7,40}", source["commit"]) is not None
            and re.fullmatch(r"[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}", source.get("boot") or "") is not None
            and all(isinstance(source.get(port), str) and re.fullmatch(r"[1-9][0-9]*", source[port])
                    for port in ("DF16", "DF20")))


def session_observed(event):
    label = event.get("event")
    if label == "recording":
        return recording_observed(event)
    if label == "buffer load":
        load = event.get("loaded") or {}
        return (type(load.get("number")) is int and type(load.get("prior")) is int and load["number"] == load["prior"] + 1
                and type(load.get("seconds")) in (int, float) and math.isfinite(load["seconds"])
                and load["seconds"] > 0 and load.get("status") == "loaded" and isinstance(load.get("requested"), str) and bool(load["requested"])
                and load.get("path") == load["requested"] and load.get("tracked") == load["number"])
    if label == "buffer save":
        requested = event.get("requested")
        return (isinstance(requested, str) and bool(requested) and
                any(isinstance(p, str) and p.startswith("dust/audio/strata/") and requested.endswith("/" + p)
                    for p in event.get("saved") or []))
    if label == "freezes":
        freeze = event.get("freeze") or {}
        voice = freeze.get("voice") or []
        if (freeze.get("active") is not True or len(voice) != 3 or voice[0] != "none" or voice[2] != "none"
                or voice[1] not in ("holdSynth","spectralSynth","holdSlot","copyHeld")):
            return False
        return (freeze.get("tier") == "standard" or
                freeze.get("tier") == "high" and freeze.get("reverb") == ["0","1","0"])
    if label == "scene changes":
        return event.get("landed") == ["2", "3", "1"]
    return False


def lost_replies_report(out):
    """A terminal socket reading and the work captured on that same pair of sockets."""
    if "boards" not in out:
        # Legacy counters still show an actual DF20 drop. There is no common
        # lifetime for the older format's independent events or console scan.
        return lost_replies(out.get("counts") or {}, [], events=[])
    boards = out["boards"] or {}
    missing, failed, text = [], [], []
    for board in SESSION_BOARDS:
        entry = boards.get(board) or {}
        source, counts = entry.get("source") or {}, entry.get("counts") or {}
        workload = entry.get("workload") or {}
        if entry and (not out.get("commit") or source.get("commit") != out["commit"]):
            missing.append("%s reading for the reported commit" % board)
            continue
        text.append("%s: DF16 %s, DF20 %s" % (board, counts.get("DF16", "unread"), counts.get("DF20", "unread")))
        if type(counts.get("DF20")) is int and counts["DF20"] > 0:
            failed.append("%s DF20 %d" % (board, counts["DF20"]))
        if not all(type(counts.get(port)) is int and counts[port] >= 0 for port in ("DF16","DF20")):
            missing.append("%s socket counts" % board)
        if not socket_source(source) or socket_board(source) != board or workload.get("source") != source:
            missing.append("%s workload on the measured sockets" % board)
            continue
        observed = set()
        for event in workload.get("events") or []:
            label, rise = event.get("event"), event.get("df20_rise")
            if not isinstance(label, str):
                continue
            text.append("%s %s" % (board, event_text(event)))
            if type(rise) is int and rise > 0:
                failed.append("%s %s DF20 +%d" % (board, label, rise))
            if session_observed(event) and type(rise) is int and rise >= 0:
                observed.add(label)
        missing.extend("%s %s" % (board, event) for event in SESSION_EVENTS if event not in observed)
        lines = workload.get("synced_lines")
        if isinstance(lines, list):
            text.extend(lines or ["%s: no `no /synced` line" % board])
        else:
            missing.append("%s workload console capture" % board)
    what = "; ".join(text)
    if failed:
        return FAILED, "#1387: sclang's socket dropped datagrams: %s. %s" % (", ".join(failed), what)
    if missing:
        return NOT_YET, "%s; owed: %s" % (what, ", ".join(missing))
    return PASSED, what


SOAK_PROCESSES = ("matron", "sclang", "scsynth")  # a soak reads each one's pid throughout


def soak_pids(summary):
    """Both soak checks use the PID sets saved by sections.soak. Their order
    says nothing about when a process was absent or changed PID."""
    problems, unread, details = [], [], []
    pids = summary.get("pids")
    if not isinstance(pids, dict):
        pids = {}
    for name in SOAK_PROCESSES:
        readings = pids.get(name)
        if not isinstance(readings, list):
            readings = []
        live = set()
        absent = False
        missing = not readings
        for pid in readings:
            if pid == "none":
                absent = True
            elif re.fullmatch(r"0*[1-9][0-9]*", str(pid)):
                live.add(str(pid).lstrip("0"))
            else:
                missing = True
        observations = sorted(live)
        if len(live) > 1:
            problems.append("%s restarted (%s)" % (name, ", ".join(observations)))
        if absent:
            problems.append("%s absent at a sample" % name)
            observations.append("absent")
        if missing:
            unread.append(name)
            observations.append("not read")
        details.append("%s %s" % (name, "/".join(observations)))
    text = ", ".join(details)
    if not problems and not unread:
        text = "one pid each (%s)" % text
    return problems, unread, text


SOAK_MINUTES = 30.0  # #6's 6.1 "for about 30 minutes", and #1387's half hour after a reload
SOAK_LOADS = 2  # 6.1's "two or three long loads and saves": each one loaded and saved


def soak_minutes(summary):
    """(the soak's length as text, what it owes): a length not recorded, or
    under SOAK_MINUTES, is a soak not made."""
    minutes = summary.get("minutes")
    if not late_number(minutes):
        return "length not recorded", "the soak's length not recorded"
    if minutes < SOAK_MINUTES:
        return "%.0f min" % minutes, "a %g min soak (%g min needed)" % (minutes, SOAK_MINUTES)
    return "%.0f min" % minutes, None


def soak_load_done(event):
    """A long load and save that completed: the slot loaded with audio
    (sections.soak's `loaded`, [seconds, "loaded"]), and the save seen
    pending under its own number, then ended with its file written
    (sections.soak_save's `save`) in a time read. A save Strata refused, or
    the engine failed, or whose outcome was never read is not one (#2050)."""
    loaded = event.get("loaded")
    held = loaded is True or (isinstance(loaded, (list, tuple)) and len(loaded) == 2 and late_number(loaded[0])
                              and loaded[0] > 0 and loaded[1] == "loaded")
    seconds, save = event.get("save_s"), event.get("save")
    written = (isinstance(save, dict) and save.get("sent") is True and type(save.get("number")) is int
               and save["number"] > 0 and save.get("file") is True)
    return held and written and late_number(seconds) and seconds >= 0


def soak_loads(summary):
    """(text, what is owed) of 6.1's long loads and saves: SOAK_LOADS of
    them completed, and none that recorded a problem."""
    events = summary.get("events")
    events = events if isinstance(events, list) else []
    done = sum(1 for event in events if isinstance(event, dict) and not event.get("problem") and soak_load_done(event))
    failed = [str(event["problem"])[:120] for event in events if isinstance(event, dict) and event.get("problem")]
    owed = []
    if failed:
        owed.append("a long load and save did not complete (%s)" % "; ".join(failed[:3]))
    if done < SOAK_LOADS:
        owed.append("%d long loads and saves completed (%d needed)" % (done, SOAK_LOADS))
    return "%d of %d long loads and saves completed" % (done, len(events)), owed


def soak_xruns(summary):
    """(Strata's xruns, the text, what is unread) from a soak's
    consoles.attribute_xruns: the counts measured only with both sides an
    integer and the counter read at two samples or more (`reads`); one
    unread is never 0 xruns (#1799). Every in-band read, the soak's read
    before its loop included, must have answered (`failed_reads` 0, #2032,
    #2051): the counter
    clears on a read, so a failed read lost the count since the read before
    it, and no share of lost intervals is a measure of the soak (the long
    loads, when a late reply is likeliest, are when #1388's xruns come).
    Strata's count, when an integer, is returned even so: a measured xrun
    fails whatever else is unread."""
    xruns = summary.get("xruns")
    xruns = xruns if isinstance(xruns, dict) else {}
    strata, rig, reads, failed = (xruns.get(key) for key in ("strata", "rig", "reads", "failed_reads"))
    own = strata if type(strata) is int and strata >= 0 else None
    if own is not None and type(rig) is int and rig >= 0 and type(reads) is int and reads >= 2:
        if type(failed) is not int or failed < 0:
            unread = ("xruns not read over the whole soak (failed in-band xrun reads not recorded; Strata's %d, "
                      "the recorder's %d)" % (own, rig))
            return own, unread, unread
        if failed:
            unread = ("xruns not read over the whole soak: %d in-band xrun reads failed, each losing the count since "
                      "the read before it (Strata's %d, the recorder's %d in the intervals read)" % (failed, own, rig))
            return own, unread, unread
        return own, "xruns %d of Strata's own and %d charged to the recorder" % (own, rig), None
    unread = ("xruns not read (the counter read at %s samples, 2 needed; Strata's %s, the recorder's %s)" % (
        reads if type(reads) is int else "unrecorded", strata, rig))
    return own, unread, unread


def soak(summary):
    """6.1: no crash or restart (one pid each), no unfiled console fault,
    no listen silent or with a dropout or zero run, no xrun of Strata's
    own (those in no rig event's window), over SOAK_MINUTES with
    SOAK_LOADS long loads and saves completed (fewer, or one that failed,
    is a soak not made: NOT YET)."""
    problems, unread, pid_text = soak_pids(summary)
    length_text, short = soak_minutes(summary)
    loads_text, owed = soak_loads(summary)
    owed = ([short] if short else []) + owed
    problems += ["a console fault: " + line for line in unfiled(summary.get("faults"))]
    for index, listen in enumerate(summary.get("listens") or []):
        for kind in ("silent", "dropouts", "zero_runs", "clicks"):
            if any(listen.get(kind) or []):
                problems.append("listen %d: %s %s" % (index + 1, kind, listen.get(kind)))
    unheard = not summary.get("listens")  # no listen taken: whether it went silent is not known
    # #6's own requirement for the row: over the half hour and its loads, sclang never crashes or goes silent
    held = not problems and not unheard and not owed
    own, xrun_text, xruns_unread = soak_xruns(summary)
    if own:
        problems.append("%d xruns of Strata's own (the recorder's measured cost is none: "
                        "xruns/recorder-cost*.json)" % own)
    growth = (summary.get("rss_growth_kb") or {}).get("matron_lua")
    what = ("%s: %s, %s, %d listens clean, %s, "
            "matron's Lua heap grew %s KB; %s" % (
                length_text, pid_text, loads_text,
                len(summary.get("listens") or []), xrun_text,
                "%.0f" % growth if growth is not None else "not read", faults_text(summary.get("faults"), console_gaps(summary))))
    if unread and not problems:
        return NOT_YET, "the pids of %s not read: whether a process restarted is not known. %s" % (
            ", ".join(unread), what)
    if unheard and not problems:
        return NOT_YET, "no listen taken: whether the sound went silent is not known (rerun the soak). " + what
    if owed and not problems:
        return NOT_YET, "not yet: %s (rerun `soak %g`). %s" % ("; ".join(owed), SOAK_MINUTES, what)
    if xruns_unread and not problems:
        return NOT_YET, "%s: whether Strata made any is not known (rerun the soak). %s" % (xruns_unread, what)
    if problems and held and not unread and not console_gaps(summary):
        # only xruns fail it: the item's own requirement held, and the row says so first
        return FAILED, ("#6's own requirement for this row, that sclang never crashes, held (one pid each, no console "
                        "fault, every listen sounding); the FAILED is #1388's xruns alone: %s. %s" % (
                            "; ".join(problems), what))
    if own:
        problems[-1] = "#1388: " + problems[-1]
    return (FAILED, "; ".join(problems) + ". " + what) if problems else (console_status(summary, PASSED), what)


# Section 8, the high-tier Pi 4 checks. Each physical buffer reply is
# [bufnum, frames, channels] from /b_info, in slot order (eight L then eight R).
def high_slot_capacity(out):
    run = out.get("run") or {}
    if not run.get("date") or not run.get("commit"):
        return NOT_YET, "the run needs its device commit and date"
    if not (out.get("model") or "").startswith("Raspberry Pi 4 Model B"):
        return NOT_YET, "requires a Raspberry Pi 4 Model B"
    if out.get("engine_tier") != "high" or out.get("lua_tier") != "high":
        return NOT_YET, "the running high tier must be observed in both Lua and the engine"
    rate, slots = out.get("server_rate"), out.get("slots") or []
    if not rate or len(slots) != 16 or any(len(row) != 3 for row in slots) or len({r[0] for r in slots}) != 16:
        return NOT_YET, "need the server rate and all sixteen distinct server buffer replies"
    seconds = out.get("lua_seconds")
    if seconds not in (16, 60, 120, 300):
        return NOT_YET, "the high tier's running slot length was unread"
    if any(channels != 1 or frames != rate * seconds for _, frames, channels in slots):
        return FAILED, "scsynth's allocated slot buffers disagree with Lua's %s s at %s Hz: %s" % (seconds, rate, slots)
    return PASSED, "%s s in Lua and all sixteen mono buffers at %s Hz" % (seconds, rate)


def setup_slot_length(out):
    status, capacity = high_slot_capacity(out)
    if status != PASSED:
        return status, capacity
    copies = out.get("copies") or []
    if (len(copies) != 14 or any(len(row) != 3 for row in copies)
            or len({row[0] for row in copies + out["slots"]}) != 30):
        return NOT_YET, "need the fourteen distinct mono buffers of the seven copy rings"
    if any(frames != 4 * out["server_rate"] or channels != 1 for _, frames, channels in copies):
        return FAILED, "the seven voices do not each have two four-second copy buffers"
    texts = out.get("texts") or []
    setting, start, running = out.get("setting"), out.get("start_setting"), out["lua_seconds"]
    if out.get("page") != "SETUP" or not texts or not setting or not start:
        return NOT_YET, "need the SETUP frame and both the current and startup buffer-length settings"
    labels = [t["y"] for t in texts if t.get("text") == "buffer length"]
    if len(labels) != 1:
        return NOT_YET, "the buffer length field was outside the capture"
    values = [t["text"] for t in texts if t.get("y") == labels[0] and t.get("align") == "right"]
    lines = [t.get("text", "") for t in texts]
    figures = "%s; SETUP setting %s; %s" % (capacity, values, ", ".join(t for t in lines if t.startswith("running:")))
    if running > start:
        return FAILED, "the allocated slot exceeds the length requested at startup. " + figures
    if values != ["%d s" % setting] or "running: high, %d s" % running not in lines:
        return FAILED, "SETUP's field or running length disagrees with the measured settings. " + figures
    required_note = None
    if setting == start and running < setting:
        required_note = next((t for t in texts if t.get("text") in
                              ["%d s -> %d s (%s)" % (setting, running, cause) for cause in ("memory", "meminfo")]), None)
        if not required_note:
            return FAILED, "the visible settings omit the memory step-down. " + figures
    if setting != start:
        required_note = next((t for t in texts if t.get("text", "").startswith("(next start)")), None)
        if not required_note:
            return FAILED, "the pending setting was not marked for the next start. " + figures
    pixels = out.get("pixels") or {}
    if not pixels.get("visible") or pixels.get("different") is None:
        return NOT_YET, "need lit pixels from the device and the rendered SETUP rows. " + figures
    if pixels["different"]:
        return FAILED, "%d pixels differ from the rendered SETUP rows. %s" % (pixels["different"], figures)
    if not pixels.get("running_ink"):
        return NOT_YET, "the capture has no ink for the running length. " + figures
    if not pixels.get("blanked_value_diff"):
        return NOT_YET, "the capture comparison did not detect an erased buffer-length value. " + figures
    if required_note:
        note = (pixels.get("notes") or {}).get(required_note["text"])
        if not note or not note.get("glyph_pixels") or note.get("missing") is None:
            return NOT_YET, "need the isolated glyph comparison for the required SETUP note. " + figures
        running_y = next(t["y"] for t in texts if t.get("text") == "running: high, %d s" % running)
        if (required_note.get("level", 0) <= 0 or required_note.get("align") != "left" or required_note.get("x") != 8
                or not labels[0] < required_note["y"] < running_y or note["missing"]):
            return FAILED, "the required SETUP note is not visible at its place between the field and running length. " + figures
    if out.get("position_restored") is not True:
        return NOT_YET, "the prior SETUP field and scroll were not confirmed restored. " + figures
    return PASSED, figures


def file_start(out):
    status, what = file_start_measurements(out)
    issues = ["%s %s: %s" % (key, probe, error) for key in ("initial", "moved")
              for probe, error in ((out.get(key) or {}).get("errors") or {}).items()]
    for name, value in (out.get("cleanup") or {}).items():
        if value != "restored":
            issues.append("cleanup %s: %s" % (name, value))
    if out.get("measurement_error"):
        issues.append(out["measurement_error"])
    return status, ". ".join([what] + issues)


def file_start_measurements(out):
    status, capacity = high_slot_capacity(out)
    if status != PASSED:
        return status, capacity
    if out["lua_seconds"] != 300 or out["server_rate"] != 48000:
        return NOT_YET, "the full 300 s slot at the norns server rate is required. " + capacity
    if out.get("slot") not in range(1, 9):
        return NOT_YET, out.get("precondition") or "no empty slot available for the file-start check"
    source = out.get("source") or {}
    frames = 300 * out["server_rate"]
    if (source.get("rate"), source.get("channels"), source.get("width"), source.get("frames")) != (96000, 2, 2, 28800000):
        return NOT_YET, "need the 300 s stereo 96 kHz PCM source"
    refs = source.get("pcm") or {}
    if (not re.fullmatch(r"[0-9a-f]{64}", source.get("sha256") or "")
            or source.get("indexes") != [0, frames // 2, frames - 1]
            or any(len(refs.get(key) or []) != 6 for key in ("0", "75"))
            or any(refs["0"][i] == refs["75"][i] for i in range(6))):
        return NOT_YET, "the first, middle and last stereo sample references must distinguish both offsets"
    decodes = out.get("decodes") or []
    failures, waiting, parts = [], [], []
    bound = None
    if len(decodes) != 3 or any(d <= 0 for d in decodes):
        waiting.append("the three decode controls were unread")
    else:
        limit = LOAD_GAP_DECODES * sorted(decodes)[1] + LOAD_GAP_SLACK_S
        stall, seen, quiet = out.get("stall_s"), out.get("proof_gap_s"), out.get("quiet_gap_s")
        if not stall or seen is None or seen < STALL_SEEN * stall or seen <= limit or quiet is None or quiet >= limit:
            waiting.append("the sclang ticker needs a quiet control below its bound and an injected stall above it")
        else:
            bound = limit
    for key, start in (("initial", 0), ("moved", 75)):
        trial = out.get(key) or {}
        before, sent = trial.get("before"), trial.get("sent")
        if (before is None or sent != before + 1 or trial.get("received") != sent or trial.get("state") != "loaded"
                or (key == "moved" and before != (out.get("initial") or {}).get("sent"))):
            waiting.append("%s load: need a fresh matching Lua and engine load number and a terminal loaded state" % key)
            continue
        expected = {"start": start, "frames": frames, "rate": source["rate"], "seconds": frames / source["rate"]}
        mismatches = [field for field, value in expected.items() if trial.get(field) is not None and trial[field] != value]
        pcm = trial.get("pcm") or []
        if len(pcm) == 6 and pcm != refs[str(start)]:
            mismatches.append("stereo samples")
        if mismatches:
            failures.append("%s load at %s s: %s differ from the source" % (key, start, ", ".join(mismatches)))
        if bound is not None and trial.get("engine_gap_s") is not None and trial["engine_gap_s"] >= bound:
            failures.append("%s load exceeded the same-run %.1f ms engine responsiveness bound" % (key, 1000 * bound))
        required = (*expected, "elapsed", "wakes", "matron_gap_s", "engine_gap_s")
        if (any(trial.get(field) is None for field in required) or len(pcm) != 6
                or not trial["wakes"] or trial["elapsed"] <= 0):
            waiting.append("%s load: audio, valid span or timed observations were incomplete" % key)
            continue
        parts.append("%s at %d s took %.2f s; largest sclang gap %.1f ms, matron %.1f ms" % (
            key, start, trial["elapsed"], 1000 * trial["engine_gap_s"], 1000 * trial["matron_gap_s"]))
    if failures or waiting:
        return (FAILED if failures else NOT_YET), "; ".join(failures + waiting + parts)
    return NOT_YET, "%s. The engine responded within %.1f ms; the acceptable total reload time needs a player's judgment." % (
        "; ".join(parts), 1000 * bound)


def tier_auto(out):
    """7.1: auto picks standard (16 s slots) on a CM3. Only a CM3 can show
    it: on any other board the item is NOT DONE, with auto's choice there."""
    model = out.get("model") or ""
    if "Compute Module 3" not in model:
        return NOT_DONE, ("auto's choice on a CM3 needs a CM3: this is a %s, where auto chose %s; the standard tier "
                          "was forced for the rest of section 7" % (model or "board not read", out.get("auto_tier")))
    what = "a %s: auto chose %s with %s s slots" % (model, out.get("auto_tier"), out.get("slot_seconds"))
    ok = out.get("auto_tier") == "standard" and str(out.get("slot_seconds")) == "16"
    return (PASSED if ok else FAILED), what


def karplus_level(out):
    """#1350 (17.6's open question): voice 1 alone as karplus, wave and fm
    at the same amp and pitch, three pitches; the karplus voice's RMS over
    its loudest 300 ms (a pluck's first 300 ms) and its peak against each
    other type's. The meter stands in for the ear (PROXY); a silent reading
    fails."""
    readings = out.get("readings") or {}
    missing = ["%s at %s Hz" % (kind, pitch) for kind, by_pitch in readings.items()
               for pitch, reading in by_pitch.items() if not reading.get("loudest")]
    parts = []
    for pitch in out.get("pitches_hz") or []:
        key = str(pitch)
        try:
            pluck = readings["karplus"][key]
            others = {kind: readings[kind][key] for kind in ("wave", "fm")}
            rms = pluck["loudest"]["rms_db"]
            many = (" (mean of %d plucks, %.1f to %.1f dB)" % ((pluck["plucks"],) + tuple(pluck["spread_db"]))
                    if pluck.get("plucks") else "")
            parts.append("%s Hz: karplus %.1f dB in its loudest 300 ms%s, %s; by peak %s" % (
                pitch, rms, many, ", ".join("%.1f dB under %s" % (o["loudest"]["rms_db"] - rms, kind)
                                      for kind, o in others.items()),
                ", ".join("%.1f dB under %s" % (o["peak_db"] - pluck["peak_db"], kind) for kind, o in others.items())))
        except (KeyError, TypeError):
            continue
    what = "; ".join(parts) + ". Voice 1 alone, the same amp, its sends at 0; the meter for the ear"
    if missing:
        return FAILED, "silent: %s. %s" % (", ".join(missing), what)
    unread = ["%s at %s Hz" % (kind, pitch) for pitch in out.get("pitches_hz") or [] for kind in KARPLUS_KINDS
              if str(pitch) not in (readings.get(kind) or {})]
    if not out.get("pitches_hz") or unread:
        return NOT_YET, "not read: %s. %s" % (", ".join(unread) or "no pitch", what)
    return PROXY, what


KARPLUS_KINDS = ("karplus", "wave", "fm")  # #1350's voice types, each read at every pitch


LOAD_STEP_READ_AFTER_S = 3.0  # section1388 reads the xruns this long after a step ends
COSTLY_EXCESS = 2  # a step costs when its trials' median excess is at least this


def load_steps_proof(proof):
    """(proved, text): the load-steps probe (section1388.load_steps_proof)
    reads failed where its files are missing (a read with no decode, a
    read after one decoded file is deleted) and done on a whole decode and
    read, so a done in its table means the step ran (#1408)."""
    if not proof:
        return False, "the load-steps probe not shown failing (step load_steps_proof)"
    wanted = (("no_decode", "read", "failed"), ("missing_file", "decode", "done"), ("missing_file", "read", "failed"),
              ("whole", "decode", "done"), ("whole", "read", "done"))
    wrong = ["%s's %s read %s (wanted %s)" % (case, step, (proof.get(case) or {}).get(step), state)
             for case, step, state in wanted if (proof.get(case) or {}).get(step) != state]
    if wrong:
        return False, "the load-steps probe's proof failed: " + "; ".join(wrong)
    return True, ("the probe read failed with no decode and with a decoded file deleted, and done on a whole decode "
                  "and read")


def load_steps(outs):
    """#1388's table: {condition: section1388's out} -> each step's xruns in
    each condition, and their excess over its own trial's median count (the
    steps and the 3 s read after each last about as long, and most cost
    nothing: the median is the trial's background, which at 600 MHz swings
    from trial to trial far more than one quiet reading before the trials
    shows). A step costs in a condition when its median excess reaches
    COSTLY_EXCESS and half the median of the trials' medians. A step that
    did not run (state failed, skipped or timeout: #1408's reads of a
    missing file) adds no xruns to its cell and is named in its row.
    Returns {cells, costly, medians, text}."""
    cells, costly, steps, medians = {}, {}, [], {}
    for condition, out in outs.items():
        for rows in out.get("trials") or []:
            ran = [row for row in rows if row.get("state", "done") == "done"]
            counts = sorted(row["xruns"] for row in ran)
            median = counts[len(counts) // 2] if counts else 0
            medians.setdefault(condition, []).append(median)
            for row in rows:
                if row["step"] not in steps:
                    steps.append(row["step"])
                cell = cells.setdefault(row["step"], {}).setdefault(condition, {"xruns": [], "excess": []})
                if row.get("state", "done") != "done":
                    cell.setdefault("not_done", []).append(row["state"])
                    continue
                cell["xruns"].append(row["xruns"])
                cell["excess"].append(row["xruns"] - median)
    for step in steps:
        for condition in outs:
            excess = sorted((cells[step].get(condition) or {}).get("excess") or [])
            background = sorted(medians.get(condition) or [0])[len(medians.get(condition) or [0]) // 2]
            if excess and excess[len(excess) // 2] >= max(COSTLY_EXCESS, background / 2.0):
                costly.setdefault(step, []).append(condition)
    lines = ["| Step | " + " | ".join(outs) + " |", "|---" * (len(outs) + 1) + "|",
             "| trial medians | " + " | ".join(", ".join(str(m) for m in medians.get(c, [])) for c in outs) + " |"]
    for step in steps:
        row = []
        for condition in outs:
            cell = cells[step].get(condition)
            text = "%s (%s)" % (", ".join(str(x) for x in cell["xruns"]),
                                ", ".join("%+d" % x for x in cell["excess"])) if cell else ""
            if cell and cell.get("not_done"):
                text += "; " + ", ".join("%d %s" % (cell["not_done"].count(s), s) for s in sorted(set(cell["not_done"])))
            row.append(text)
        lines.append("| %s | %s |" % (step, " | ".join(row)))
    return {"cells": cells, "costly": costly, "medians": medians, "text": "\n".join(lines)}


# #1388 and #1404 after the fix (section1388.load_gaps): each load's xruns
# and sclang's largest gap (a 1 ms ticker in sclang) while voices play
BEFORE_1388_COMMIT = "70464358"  # the commit before #1388's fix: its runs are the contrast, never the verdict
# The commits known to hold #1388's fix (a4b2ddd5) or to descend from it, oldest first, each checked with
# `git merge-base --is-ancestor a4b2ddd5 <commit>` when added (the rig cannot run git on evidence): a run counts
# only at one of these; any other commit, or none recorded, is not counted and keeps the row from PASSED
FIX_1388_COMMITS = ("085a86bbb132eb571a1d8d0a02e8b9930fdb6006",  # landing 11 (#1403), the device's in out2
                    "3f89603977b9dd1a25ec8bea65aff903a7d9c4f4")  # main on 2026-12-02
# the engine check's own rule for a load's largest gap (test/engine_check/buffers.scd, checkLoadTimes):
# under this many times the check's decode alone (at most a standard slot's frames, timed in the same run)
LOAD_GAP_DECODES = 3
LOAD_GAP_SLACK_S = 0.005  # and this
STALL_SEEN = 0.8  # the ticker's proof: an injected stall of sclang reads at least this share of its length
# How many loads a pass needs at each slot length: with none of n loads failing, a failure rate p is ruled out
# at confidence c when (1 - p) ** n <= 1 - c, so n = ceil(log(1 - c) / log(1 - p)): 29 rule out one load in
# ten at 95 % (rule-changes.md); fewer is NOT YET, a failure needs only the loads that show it
LOAD_RATE_RULED_OUT = 0.1
RULE_OUT_CONFIDENCE = 0.95
MIN_LOADS_1388 = 29


def ruled_out_rate(n):
    """The failure rate n trials with none failing rule out at
    RULE_OUT_CONFIDENCE (1 when there is none)."""
    return 1 - (1 - RULE_OUT_CONFIDENCE) ** (1.0 / n) if n else 1.0


def ruled_out_text(n, what):
    return "%d %s rule out %s at more than %.1f %% of them at %.0f %%" % (
        n, "trials" if n != 1 else "trial", what, ruled_out_rate(n) * 100, RULE_OUT_CONFIDENCE * 100)


def loads_short(label, held):
    """Why `held` loads at a length are short of a pass, or None."""
    if held >= MIN_LOADS_1388:
        return None
    return "%s: %d loads held, %d needed (to rule out a failure at one load in %d at %.0f %%)" % (
        label, held, MIN_LOADS_1388, round(1 / LOAD_RATE_RULED_OUT), RULE_OUT_CONFIDENCE * 100)


def same_commit(recorded, known):
    """Whether a recorded commit names `known` (whole, or by a prefix of 8
    or more characters either way)."""
    recorded, known = (recorded or "").strip().lower(), known.strip().lower()
    return len(recorded) >= 8 and (known.startswith(recorded) or recorded.startswith(known))


def load_cpu_mode(run):
    """Classify observed Pi 4 scaling caps; a legacy flag cannot establish all four clocks."""
    if "core_limits_khz" not in run and "hardware_max_khz" not in run:
        if run.get("cpu_limited") is False:
            return "legacy full"
        return "legacy limited" if run.get("cpu_limited") is True else "unread"
    model = run.get("model")
    limits, maxima = run.get("core_limits_khz"), run.get("hardware_max_khz")
    if (not isinstance(model, str) or not model.startswith("Raspberry Pi 4 Model B")
            or not all(isinstance(values, list) and len(values) == 4 and
                       all(type(n) is int and n > 0 for n in values) for values in (limits, maxima))
            or any(maximum <= 600000 or cap > maximum for cap, maximum in zip(limits, maxima))):
        return "unread"
    if limits == maxima:
        return "full"
    return "600 MHz" if limits == [600000] * 4 else "other limit"


def fix_runs(runs, known=FIX_1388_COMMITS):
    """The load_gaps runs sorted by the commit each recorded: (fixed:
    {(slot seconds, CPU mode): [runs]}, every run of a commit in
    `known`; before: the commit before the fix's runs, the contrast;
    unplaced: [reason] for each run of any other commit or none, which
    the rig cannot place after the fix). Every run counts, in the order
    given: none replaces another."""
    fixed, before, unplaced = {}, [], []
    for run in runs:
        commit = run.get("commit")
        if any(same_commit(commit, k) for k in known):
            mode = load_cpu_mode(run)
            if ((mode == "full" and run.get("cpu_limited") is not False)
                    or (mode == "600 MHz" and run.get("cpu_limited") is not True)):
                mode = "unread"
            fixed.setdefault((int(run["slot_seconds"]), mode), []).append(run)
        elif same_commit(commit, BEFORE_1388_COMMIT):
            before.append(run)
        else:
            unplaced.append("%s (%s s slots): %s" % (
                run.get("file") or "a run", run.get("slot_seconds"),
                ("commit %s, not among the commits known to hold the fix (judge.FIX_1388_COMMITS)" % commit[:8])
                if commit else "commit not recorded"))
    return fixed, before, unplaced


def pooled_loads(runs):
    """Every run's loads and shams at one slot length, pooled: {loads,
    shams (None when no run had any), quiet xruns and spans, and where
    each load's xrun is ([(file, load number, xruns)])}."""
    loads = [t["xruns"] for run in runs for t in run.get("trials") or []]
    shammed = [run for run in runs if "shams" in run]
    shams = [t["xruns"] for run in shammed for t in run["shams"]] if shammed else None
    holders = [(run.get("file") or "a run", index + 1, t["xruns"]) for run in runs
               for index, t in enumerate(run.get("trials") or []) if t["xruns"]]
    return {"loads": loads, "shams": shams, "quiet_xruns": sum(run["quiet"]["xruns"] for run in runs if "quiet" in run),
            "quiet_spans": ["%s s" % run["quiet"]["seconds"] for run in runs if "quiet" in run], "holders": holders,
            "runs": len(runs)}


def pooled_text(label, pool):
    shams = pool["shams"]
    text = "%s (%d run%s): %d xrun%s at %d loads, %s, %d in %d quiet span%s (%s)" % (
        label, pool["runs"], "" if pool["runs"] == 1 else "s", sum(pool["loads"]),
        "" if sum(pool["loads"]) == 1 else "s", len(pool["loads"]),
        "%d at %d shams" % (sum(shams), len(shams)) if shams is not None else "no shams",
        pool["quiet_xruns"], len(pool["quiet_spans"]), "" if len(pool["quiet_spans"]) == 1 else "s",
        ", ".join(pool["quiet_spans"]) or "none")
    if pool["holders"]:
        text += "; the xruns: " + ", ".join("%d at %s's load %d" % (x, f, n) for f, n, x in pool["holders"])
    return text


def excess_load_xruns(pool):
    shams = pool["shams"]
    return bool(shams) and sum(pool["loads"]) * len(shams) > sum(shams) * len(pool["loads"])


def load_proxy_1388(run, mode):
    return mode == "600 MHz" and run.get("slot_seconds") in (16, "16") and run.get("tier") == "standard"


def load_xruns_1388(runs):
    """#1388: no more xruns at the loads of a 16 s and a 60 s slot with
    voices playing than at the shams (every call of a load trial but the
    load: the rig's own background), every run of a commit known to hold
    the fix pooled at each length (judge.FIX_1388_COMMITS; a run of any
    other commit or none is not counted, and keeps the row NOT YET), and
    the CM3 proxy's figure given (a fixed standard/16 s run with the cores limited: told,
    not judged, as #1388's acceptance asks). The loads fail when their
    xruns pass the shams' pooled count scaled to the loads' number: the
    shams and quiet spans measured the background at none (rule-changes.md),
    so an xrun at a load is the load's, and #1388 expects 0. A run of the
    commit before the fix is the contrast, told."""
    fixed, before, unplaced = fix_runs(runs)
    parts, over, owed = [], [], []
    for length in (16, 60):
        pool = pooled_loads(fixed.get((length, "full"), []))
        if not pool["loads"]:
            owed.append("no load measured at %d s slots on the fixed commit" % length)
            continue
        parts.append(pooled_text("%d s slots" % length, pool))
        short = loads_short("%d s slots" % length, len(pool["loads"]))
        if short:
            owed.append(short)
        elif not pool["holders"]:
            parts.append("its %d loads rule out an xrun at more than %.1f %% of loads at %.0f %%" % (
                len(pool["loads"]), ruled_out_rate(len(pool["loads"])) * 100, RULE_OUT_CONFIDENCE * 100))
        if pool["shams"] is None or not pool["shams"]:
            owed.append("no shams at %d s slots" % length)
        elif excess_load_xruns(pool):
            over.append("%d s slots: %d xrun%s at %d loads against %d at %d shams" % (
                length, sum(pool["loads"]), "" if sum(pool["loads"]) == 1 else "s", len(pool["loads"]),
                sum(pool["shams"]), len(pool["shams"])))
    proxy_runs = []
    for (length, mode), group in sorted(fixed.items()):
        if mode == "full" and length in (16, 60):
            continue
        others = []
        for run in group:
            if load_proxy_1388(run, mode):
                proxy_runs.append(run)
            else:
                others.append(run)
        if others:
            pool = pooled_loads(others)
            parts.append(pooled_text("%d s slots (%s, told)" % (length, mode), pool))
            # Keep observed historical failures with their own shams. A flag alone
            # cannot qualify these loads for the full-speed or proxy denominator.
            if mode == "legacy full" and length in (16, 60) and excess_load_xruns(pool):
                over.append("%d s slots: observed excess load xruns; historical full-speed flag only" % length)
    proxy = pooled_loads(proxy_runs)
    if proxy["loads"]:
        parts.append("the CM3 proxy's figure, %s (told, not judged: %s)" % (pooled_text("16 s slots", proxy), CM3_PROXY))
    else:
        owed.append("the CM3 proxy's figure not given (`step tier standard 16`, then `step load_gaps 3 600` on a "
                    "fixed commit)")
    parts += ["before the fix (%s), %s s slots: %s" % (BEFORE_1388_COMMIT, run["slot_seconds"],
                                                         [t["xruns"] for t in run.get("trials") or []])
              for run in before]
    if unplaced:
        parts.append("not counted: " + "; ".join(unplaced))
        owed.append("%d run%s the rig cannot place after the fix" % (len(unplaced), "" if len(unplaced) == 1 else "s"))
    what = "; ".join(parts) or "no load_gaps run"
    if over:
        return FAILED, "; ".join(over) + ". " + what
    if owed:
        return NOT_YET, "; ".join(owed) + ". " + what
    return PASSED, what


def load_gap_1404(runs):
    """#1404: the largest stretch sclang serves no command during a 16 s,
    60 s and 300 s load is under the engine check's bound (LOAD_GAP_DECODES
    times the decode alone timed in the same run, and LOAD_GAP_SLACK_S): a
    snapshot's writeback no longer holds it. Every run of a commit known to
    hold the fix counts (judge.FIX_1388_COMMITS), each against its own
    bound and only once its ticker read an injected stall (STALL_SEEN); a
    length needs one such run with loads; the quiet gap, the runs that
    cannot be judged and the commit before the fix's figures told."""
    fixed, before, unplaced = fix_runs(runs)
    parts, problems, owed = [], [], []
    for length in (16, 60, 300):
        judged, why, loads, violations = 0, [], 0, 0
        failures_before = len(problems)
        for run in fixed.get((length, "full"), []) + fixed.get((length, "legacy full"), []):
            gaps = [t["gap_s"] for t in run.get("trials") or []]
            decodes = sorted(run.get("decodes_s") or [])
            bound = LOAD_GAP_DECODES * decodes[len(decodes) // 2] + LOAD_GAP_SLACK_S if decodes else None
            parts.append("%d s%s: largest gaps %s ms (quiet %s ms; bound %s ms, %d times the decode alone %s ms and "
                         "%.0f ms; a %s s stall read %s s)" % (
                             length, " (%s)" % run["file"] if run.get("file") else "",
                             [round(g * 1000, 1) for g in gaps], round(run["quiet"]["gap_s"] * 1000, 1),
                             round(bound * 1000, 1) if bound else None, LOAD_GAP_DECODES,
                             [round(d * 1000, 1) for d in decodes], LOAD_GAP_SLACK_S * 1000,
                             run["proof"]["stall_s"], run["proof"]["gap_s"]))
            if not gaps:
                why.append("a run with no load")
            elif run["proof"]["gap_s"] < STALL_SEEN * run["proof"]["stall_s"]:
                why.append("a run whose ticker missed its stall")
            elif bound is None:
                why.append("a run with no decode timed")
            else:
                if load_cpu_mode(run) == "full":
                    judged += 1
                    loads += len(gaps)
                    violations += sum(gap >= bound for gap in gaps)
                else:
                    why.append("historical full-speed flag only")
                if max(gaps) >= bound:
                    problems.append("%d s: sclang served no command for %.0f ms (bound %.0f ms)" % (
                        length, max(gaps) * 1000, bound * 1000))
        if not judged:
            owed.append("%d s: no load judged on the fixed commit%s" % (length, " (%s)" % ", ".join(why) if why else ""))
        elif loads_short("%d s" % length, loads):
            owed.append(loads_short("%d s" % length, loads))
        elif violations:
            parts.append("%d s: %d of %d loads reached or exceeded the gap bound" % (length, violations, loads))
        elif len(problems) == failures_before:
            parts.append("%d s: %d loads judged rule out a gap over the bound at more than %.1f %% of loads at %.0f %%"
                         % (length, loads, ruled_out_rate(loads) * 100, RULE_OUT_CONFIDENCE * 100))
    parts += ["before the fix (%s), %s s: %s ms" % (BEFORE_1388_COMMIT, run["slot_seconds"],
                                                     [round(t["gap_s"] * 1000, 1) for t in run.get("trials") or []])
              for run in before]
    if unplaced:
        parts.append("not counted: " + "; ".join(unplaced))
        owed.append("%d run%s the rig cannot place after the fix" % (len(unplaced), "" if len(unplaced) == 1 else "s"))
    what = "; ".join(parts) or "no load_gaps run"
    if problems:
        return FAILED, "; ".join(problems) + ". " + what
    if owed:
        return NOT_YET, "; ".join(owed) + ". " + what
    return PASSED, what


INPUT_TONE_HZ = 440.0


def technique3(readings):
    """Technique 3's proof (an input with no cable): a voice on the input
    source, Strata's output read with no cable (before), with softcut's
    output connected to crone's input (cabled), and with it pulled again
    (after). Proved when only the cabled reading sounds, at 440 Hz within
    1.5 %. Returns (proved, text)."""
    before, cabled, after = (readings.get(key) or {} for key in ("before", "cabled", "after"))
    problems = []
    for name, reading in (("with no cable", before), ("with the cable pulled again", after)):
        if not reading.get("silent", False):
            problems.append("the input voice sounded %s (%s dB)" % (name, reading.get("rms_db")))
    freq = cabled.get("freq_hz")
    if cabled.get("silent", True) or freq is None:
        problems.append("the input voice was silent with the cable")
    elif abs(freq - INPUT_TONE_HZ) > INPUT_TONE_HZ * 0.015:
        problems.append("the cabled tone read %.1f Hz, not 440" % freq)
    what = "no cable: %s dB; cabled: %s Hz at %s dB; pulled again: %s dB" % (
        before.get("rms_db"), freq, cabled.get("rms_db"), after.get("rms_db"))
    return (not problems), ("; ".join(problems) + ". " if problems else "") + what


def type_costs(out):
    """#1392's figures: xruns per window at 600 MHz on the standard tier with
    one voice of each type running (cheapest first), and with seven voices
    of the cheapest. PROXY (the stand-in's figures); FAILED when the proxy
    did not hold."""
    if out.get("tier") != "standard" or not out.get("cpu_limited"):
        return FAILED, "the proxy did not hold (tier %s, CPU limited %s)" % (out.get("tier"), out.get("cpu_limited"))
    single = out.get("single") or {}
    ranked = sorted(single.items(), key=lambda pair: (pair[1], pair[0]))
    seven = out.get("seven") or {}
    what = "xruns per %s s, 600 MHz, standard tier; one voice: %s; seven voices of %s: %s. %s" % (
        out.get("seconds"), ", ".join("%s %d" % pair for pair in ranked) or "none", seven.get("key"),
        seven.get("xruns"), CM3_PROXY)
    if not single or seven.get("xruns") is None:
        return NOT_YET, "not measured: %s. %s" % ("no type alone" if not single else "seven voices", what)
    return PROXY, what


TAKE_S = 16.0
# 7.5's take should have ended by this long after the press: save_take turns the record sync and threshold off, so
# the take starts once the press reaches the engine (at most 0.32 s behind the gate's largest burst, the engine-gate
# notes) and runs TAKE_S, with its 5 ms stop fade; one poll period and its reply limit (0.25 s each,
# section17.SESSION_TAKE_POLL_S) make about 16.8 s. The rest is margin for a 600 MHz CM3 serving late, which no
# figure on record bounds. A read sclang answers after it with no report for the take's number fails 7.5 (#2033)
TAKE_END_S = 24.0


def take_recorded(take):
    """7.5's take as save_take saw it (#2033): (True, text) when the engine
    reported the take's own number ended (it recorded, whether or not its
    `recording` was seen); (False, text) when it never recorded: canceled,
    or no report for the number in a read sclang answered after the take's
    expected end (`answered_after_end`, TAKE_END_S after the press); (None,
    text) otherwise: no slot state before the press, no number, the
    reports unread, sclang answering only before the take
    could end, the take only armed, or its end not seen. A wrong FAILED is
    as bad as a wrong PASSED (review round 1)."""
    if not isinstance(take, dict) or not isinstance(take.get("before"), dict):
        return None, "slot 8's state before the press not read"
    before = take["before"]
    seen = "slot 8 %s with %s s before the press" % (before.get("status"), before.get("seconds"))
    number, states = take.get("number"), take.get("states")
    answered, late = take.get("answered"), take.get("answered_after_end")
    if (type(number) is not int or number <= 0 or not isinstance(states, list)
            or not all(type(count) is int and count >= 0 for count in (answered, late))):
        return None, "the take's engine reports not read (%s)" % seen
    if "canceled" in states:
        return False, "slot 8 never recorded the take: recording %d canceled (engine states %s; %s)" % (
            number, states, seen)
    if "ended" in states:
        return True, "recording %d seen ending (engine states %s; %s)" % (number, states, seen)
    if not states and late:
        return False, ("slot 8 never recorded the take: no report for recording %d in %d reads answered after "
                       "its expected end (%s)" % (number, late, seen))
    return None, "recording %d's %s (%s)" % (
        number, "end not seen" if states else "engine state not read after its expected end", seen)


def cm3_save(out):
    """7.5 under the CM3 proxy: a 16 s take recorded with the patterns
    playing, then saved: `saving` then `saved`, matron answering and the
    steps' clocks not stalling (long_save's rule); NOT YET until the MIDI
    half is measured; FAILED when the proxy did not hold. The take's own
    length (`take_seconds`, TAKE_S) is judged, never 3.3's long file; a
    length not read is NOT YET; clean with the MIDI half, PROXY (#1805)."""
    problems = []
    if out.get("tier") != "standard" or not out.get("cpu_limited"):
        problems.append("the proxy did not hold (tier %s, CPU limited %s)" % (out.get("tier"), out.get("cpu_limited")))
    take = out.get("take_seconds")
    try:
        seconds = float(take) if isinstance(take, (str, int, float)) and type(take) is not bool else None
    except ValueError:
        seconds = None
    if seconds is not None and not math.isfinite(seconds):
        seconds = None
    if seconds is not None and seconds < TAKE_S - 0.5:
        problems.append("the take holds %s s, not %.0f" % (take, TAKE_S))
    if out.get("patterns_on") != "true":
        problems.append("the patterns were not playing")
    # the take judged is one the step saw recorded, never the slot's earlier audio (#2033)
    recorded, take_text = take_recorded(out.get("take"))
    if recorded is False:
        problems.append(take_text)
    verdict, what = long_save(out, slot=8, long_file=False)
    what = "a %s s take with the patterns playing (%s); %s. %s" % (take, take_text, what, CM3_PROXY)
    if problems or verdict == FAILED:
        return FAILED, "; ".join(problems) + ("; " if problems else "") + what
    if recorded is None:
        return NOT_YET, "not yet: the take not seen being recorded (rerun `step save_take`). " + what
    if seconds is None:
        return NOT_YET, "not yet: the take's length not read (rerun `step save_take`). " + what
    return PROXY if verdict == PASSED else verdict, what


BACKGROUND_SIGMAS = 3.0  # xruns over the idle background's count by more than 3 sigma (Poisson) and one fail


PROXY_IDLE_SECONDS = 30


def proxy_idle(state):
    """Readbacks bracketing a stopped-voices window on the four-core Pi 4."""
    return (isinstance(state, dict) and state.get("tier") == "standard" and str(state.get("slot_seconds")) == "16"
            and state.get("core_limits_khz") == [600000] * 4 and all(state.get(key) == 0 for key in (
                "server_voice_nodes", "record_nodes", "held_notes", "cutting_notes"))
            and state.get("running") == "0000000"
            and all(state.get(key) == "false" for key in ("tour", "patterns", "fading")))


def background_bound(out):
    """The idle background's xruns scaled to the measured window, and the
    count over which the window fails (expected + 3 sqrt(expected) + 1);
    (None, 0) with no background measured (then any xrun fails)."""
    background = out.get("background")
    if not background or not out.get("window_s"):
        return None, 0
    expected = background["xruns"] * out["window_s"] / float(background["window_s"])
    return expected, expected + BACKGROUND_SIGMAS * expected ** 0.5 + 1


def record_load(out, item):
    """#6 8.1/8.2 on the Pi 4. The second board needs its own run."""
    import math
    import section8_load as load
    from statistics import median

    def number(v):
        return type(v) in (int, float) and math.isfinite(v)

    def vector(row, length):
        return isinstance(row, list) and len(row) == length and all(number(v) for v in row)

    def owed(why):
        return NOT_YET, "Recording workload unverified: %s. Actual CM3 also owed." % why

    if "Raspberry Pi 4" not in (out.get("model") or "") or out.get("tier") != "high":
        return owed("board and high tier")
    clocks = out.get("max_khz")
    if not vector(clocks, 4) or min(clocks) <= 0 or clocks != out.get("hardware_khz"):
        return owed("full speed on all four cores")
    cases = out.get("cases") or {}
    def allocation(case):
        return next((f[-1] for f in case.get("faults") or []
                     if isinstance(f, (list, tuple)) and len(f) >= 3 and f[1] == "alloc failed" and isinstance(f[-1], str)), None)

    if item == "8.2":
        for n, first in ((1, 1), (8, 2)):
            case = cases.get(str(n)) or {}
            fault = allocation(case)
            if fault and case.get("requested_slots") == list(range(first, n+1)):
                return FAILED, "Pi 4, %d writers requested: %s. Actual CM3 owed." % (n, fault)
    incomplete, notes, errors = [], [], []
    baseline_fault = allocation(cases.get("0") or {})
    if baseline_fault:
        incomplete.append("zero-writer allocation control: " + baseline_fault)
    proof = out.get("stall_proof") or {}
    if (proof.get("stall_s") != load.section1388.STALL_S or not number(proof.get("gap_s")) or
            proof["gap_s"] < STALL_SEEN * proof["stall_s"]):
        incomplete.append("sclang ticker saw the known stall")
    floor = 10 ** (LATE_SILENT_DB / 20)
    quiet = out.get("quiet_levels")
    if not quiet or any(not vector(q, 7) or any(v < 0 or v >= floor for v in q) for q in quiet):
        incomplete.append("stopped voices on the seven taps")
    mute = out.get("mute_levels") or []
    if len(mute) != 7 or any(not vector(levels, 7) or min(levels) < 0 or
                             [i for i, v in enumerate(levels) if v < floor] != [voice]
                             for voice, levels in enumerate(mute)):
        incomplete.append("individually muted tap controls")
    control = out.get("replacement_control") or []
    from_synth = [r["level"] for r in control if r.get("source") == 0 and number(r.get("level"))]
    settled_control = [r["level"] for r in control if r.get("source") == 8 and r.get("tails") == 0
                       and number(r.get("level"))]
    if (not from_synth or median(from_synth) < floor or len(settled_control) < 2 or
            not any(r.get("source") == 8 and r.get("tails") and number(r.get("level")) and r["level"] >= floor
                    for r in control) or median(settled_control) >= floor):
        incomplete.append("deliberately silent replacement after its fading synth ended")
    plan = load.switch_plan()
    route = load.READER_SOURCES.copy()
    expected = [route.copy()]
    for voice, source in plan:
        route[voice] = source
        expected.append(route.copy())

    references, settled_refs = [], {}

    def check(n):
        case = cases.get(str(n)) or {}
        label = "%d writer(s)" % n

        def missing(reason):
            incomplete.append(label + ", " + reason)

        if console_gaps(case) or case.get("console_marks") != [True, True] or not isinstance(case.get("faults"), list):
            missing("both console captures")
        if not case.get("done"):
            return missing("switch completion")
        counts = case.get("counts") or {}
        if any((counts.get(side) or {}).get("setGrainSource") != len(plan) for side in ("lua_names", "sclang_names")):
            return missing("sent and received source changes")
        rows = case.get("rows") or []
        observed, changes, times = [], [], []
        for r in rows:
            if (r.get("running") != [1]*7 or r.get("sizes") != [load.MAX_SIZE_S]*7 or
                    r.get("loops") != [1]*n + [0]*(8-n) or not vector(r.get("heads"), 8) or
                    any(h < 0 for h in r["heads"][:n]) or r["heads"][n:] != [-1]*(8-n)):
                return missing("seven running grains at maximum and the requested pre-master writers")
            if (not number(r.get("t")) or
                    (times and r["t"] <= times[-1])):
                return missing("server meter time")
            times.append(r["t"])
            if not observed or observed[-1] != r.get("sources"):
                observed.append(r.get("sources"))
                changes.append(r["t"])
        if observed != expected:
            return missing("applied route sequence")
        # The server's frame counter may wrap at the loop boundary. It
        # must change between every pair of observations during switching.
        switched = [r for r in rows if changes[1] <= r["t"]]
        if any(a["heads"][i] == b["heads"][i] for a,b in zip(switched, switched[1:]) for i in range(n)):
            return missing("applied route sequence and advancing heads")
        during = case.get("cpu_during") or []
        covered = ([s.get("switch") for s in during] == list(range(len(plan)+2)) and
                   all(number(s.get("cpu")) and s["cpu"] >= 0 and number(s.get("at")) and
                       type(s.get("xruns")) is int and s["xruns"] >= 0 for s in during) and
                   all(b["at"] > a["at"] for a,b in zip(during[:-2], during[1:-1])))
        # Each tagged read is made by the switch clock itself. A missing
        # read elsewhere prevents full coverage but cannot unmeasure a fault.
        tagged = [s for s in during if type(s.get("switch")) is int and 1 <= s["switch"] <= len(plan)
                  and number(s.get("at"))]
        loads = [s["cpu"] for s in tagged if number(s.get("cpu")) and s["cpu"] >= 0]
        xrun_reads = {}
        for s in tagged:
            if type(s.get("xruns")) is int and s["xruns"] >= 0:
                # A repeated report of the same dwell adds no second count.
                k = s["switch"]
                xrun_reads[k] = max(xrun_reads.get(k, 0), s["xruns"])
        xruns = sum(xrun_reads.values())
        xrun_detail = "%d xruns" % xruns
        if not xrun_reads:
            xrun_detail = "xruns unmeasured"
        elif len(xrun_reads) < len(plan):
            xrun_detail += " observed across %d/%d dwell ends" % (len(xrun_reads), len(plan))
        cpu = max(loads, default=None)
        # The first reading precedes the switch clock. Subsequent dwell
        # times are quantized by the meter, one sample at each endpoint.
        interval = load.section7.SWITCH_INTERVAL_S
        if any(abs(b - a - interval) > 2 / load.METER_HZ for a, b in zip(changes[1:], changes[2:])):
            reason = "fast applied switches on the meter clock"
            if covered:
                reason += " (observed at %d dwell ends: %.1f%% peak JACK, %d xruns)" % (len(plan), cpu, xruns)
            elif len(xrun_reads) < len(plan):
                reason += " (" + xrun_detail + ")"
            return missing(reason)
        fault = allocation(case)
        if n and item == "8.2" and fault:
            errors.append("%s verified active: %s" % (label, fault))
        capture = case.get("capture") or {}
        before, after = case.get("bytes_before"), case.get("bytes_after")
        channels = capture.get("channels") or []
        live = (number(before) and number(after) and load.WAV_HEADER_BYTES < before < after and
                case.get("live_after") is True and number(capture.get("seconds")) and
                capture["seconds"] >= len(plan) * interval)
        if not live or len(channels) != 2:
            missing("stereo recording overlapping the workload")
        else:
            for i, ch in enumerate(channels):
                if ch.get("silent") is True:
                    (errors if n and item == "8.1" else incomplete).append("%s: silent output channel %d" % (label, i+1))
                if ch.get("silent") is not False or ch.get("dropouts_measurable") is not True:
                    missing("audible stereo dropout measurement")
                for field in ("dropouts", "zero_runs"):
                    gaps = ch.get(field)
                    if not isinstance(gaps, list):
                        missing("stereo " + field)
                    elif gaps and item == "8.1":
                        (errors if n else incomplete).append("%s, channel %d: %s %s" % (label, i+1, len(gaps), field))
        samples = case.get("samples") or []
        if (len(samples) < 2 or not all(number(s.get("t")) for s in samples)):
            missing("process samples during the workload")
        gap = case.get("matron_gap") or {}
        try:
            matron_ms, wakes = float(gap["max_ms"]), int(gap["wakes"])
        except (KeyError, ValueError, TypeError):
            matron_ms, wakes = None, 0
        if (not number(matron_ms) or matron_ms <= 0 or wakes <= 0 or
                not number(case.get("gap_s")) or case["gap_s"] <= 0):
            missing("matron and sclang wake gaps")
        load_failure = item == "8.1" and ((cpu is not None and cpu >= PI4_CPU_BOUND) or xruns > 0)
        if not covered:
            reason = "CPU coverage from inside the switches"
            if len(xrun_reads) < len(plan) and not load_failure:
                reason += " (" + xrun_detail + ")"
            missing(reason)
        else:
            notes.append("%s: %.1f%% peak JACK, %d xruns; sclang gap %s s, matron %s ms" %
                         (label, cpu, xruns, case.get("gap_s"), matron_ms))
        if load_failure:
            cpu_detail = "observed CPU %s%%" % cpu if cpu is not None else "CPU unmeasured"
            (errors if n else incomplete).append("%s: %s, %s" % (label, cpu_detail, xrun_detail))
        if baseline_fault:
            return  # the zero-writer audio is unusable as a voice-level reference
        groups = []
        for row in rows:
            if not groups or groups[-1][0]["sources"] != row["sources"]:
                groups.append([])
            groups[-1].append(row)
        def voice_read(row, key, voice):
            values = row.get(key)
            if isinstance(values, list) and voice < len(values):
                value = values[voice]
                if number(value) and value >= 0:
                    return value
            return None

        medians, absent = [], set()
        for group in groups:
            levels = []
            for v in range(7):
                reads = [voice_read(r, "levels", v) for r in group]
                if len(reads) < 2 or None in reads:
                    absent.add(v+1)
                    levels.append(None)
                else:
                    levels.append(median(reads))
            medians.append(levels)
        if absent:
            missing("repeated tap levels for voices %s" % sorted(absent))
        ratio = 10 ** (-wavmeasure.RELATIVE_FLOOR_DB / 20)
        if n == 0:
            silent = {v+1 for levels in medians for v, value in enumerate(levels)
                      if value is not None and value < floor}
            references.extend([[value if value is not None and value >= floor else None for value in levels]
                               for levels in medians])
        else:
            if len(references) != len(medians):
                return missing("zero-writer tap control")
            silent = {v+1 for j, levels in enumerate(medians) for v in range(7)
                      if levels[v] is not None and references[j][v] is not None and
                      levels[v] < max(floor, ratio * references[j][v])}
        # During each block one replacement remains in place for the old
        # synths' release. Other voices still switch every 150 ms. Listen
        # again using only samples taken after the old nodes have freed.
        start = 1
        for held, block in load.switch_blocks():
            settled = []
            block_start = start
            start += len(block)
            for group in groups[block_start:start]:
                for row in group:
                    level = voice_read(row, "levels", held)
                    if voice_read(row, "tails", held) != 0 or level is None:
                        settled.clear()
                    else:
                        settled.append((row["t"], level))
            if len(settled) < 3 or settled[-1][0] - settled[0][0] < interval - 1/load.METER_HZ:
                missing("sustained post-fade reads for voice %d" % (held+1))
                continue
            settled_level = median(value for _, value in settled)
            if n == 0:
                if settled_level < floor:
                    silent.add(held+1)
                else:
                    settled_refs[block_start] = settled_level
            elif block_start not in settled_refs:
                missing("zero-writer post-fade control for voice %d" % (held+1))
            elif settled_level < max(floor, ratio * settled_refs[block_start]):
                silent.add(held+1)
        if silent:
            msg = "%s: silent taps %s" % (label, sorted(silent))
            if n == 0:
                incomplete.append(msg)
            elif item == "8.2":
                errors.append(msg)

    for n in (0, 1, 8):
        check(n)
    if errors:
        detail = (" Also unverified: " + "; ".join(incomplete) + ".") if incomplete else ""
        return FAILED, "Pi 4: " + "; ".join(errors) + "." + detail + " Actual CM3 owed."
    if incomplete:
        return owed("; ".join(incomplete))
    return NOT_YET, "Pi 4 measured. " + "; ".join(notes) + ". Actual CM3 owed."


def by_voice(records, voice):
    """Live observations may have integer keys; JSON uses their string form."""
    return records.get(str(voice), records.get(voice)) if isinstance(records, dict) else None


def applied_stagger(changes):
    """Every change of the nine nontrivial rounds in global order. Each
    pair of observer ticks brackets the engine change on the same clock.
    The seven initial synth requests are no-ops and the final return is
    deliberately simultaneous; only the 63 staggered edges are paced."""
    sources = (0, 1, 9, 11, 0, 1, 9, 11, 0, 1, 0)
    events = []
    for voice in range(1, 8):
        history = by_voice(changes, voice)
        if not isinstance(history, list) or len(history) != len(sources):
            return False
        for round_idx, (entry, source) in enumerate(zip(history, sources)):
            if not (isinstance(entry, list) and len(entry) == 4 and entry[:2] == [source, 0.5]
                    and all(type(bound) is int for bound in entry[2:]) and entry[2] <= entry[3]):
                return False
            if round_idx and history[round_idx - 1][3] > entry[2]:
                return False
            if round_idx not in (0, len(sources) - 1):
                events.append((round_idx, voice, entry[2], entry[3]))
    events.sort()
    if any(earlier[3] > later[2] for earlier, later in zip(events, events[1:])):
        return False  # shared or out-of-order observation: the changes did not establish a stagger
    # The first edge must have a time compatible with *every* later
    # bracket. Pairwise checks alone let a 100 or 200 ms clock drift by
    # another 50 ms on each of the 62 intervals and still qualify.
    earliest = max(lower - 150 * i for i, (_, _, lower, _) in enumerate(events))
    latest = min(upper - 150 * i for i, (_, _, _, upper) in enumerate(events))
    return earliest <= latest


def stress_observations(out, problems, unread):
    if out.get("switches_done") is not True:
        unread.append("completion of the fast source switches")
    if out.get("grain_size_raw") != [1] * 7:
        unread.append("maximum grain size on all seven voices")
    changes = out.get("source_changes") or {}
    levels = out.get("voice_db") or {}
    solos = out.get("solo_channels") or {}
    if not applied_stagger(changes):
        unread.append("the applied 150 ms source stagger at maximum grain size on all seven voices")
    for voice in range(1, 8):
        channels = by_voice(solos, voice)
        if (isinstance(channels, list) and len(channels) == 2
                and all(isinstance(c, dict) and all(isinstance(c.get(key), (int, float)) and math.isfinite(c[key])
                        for key in ("rms_db", "peak_db")) for c in channels)):
            if by_voice(levels, voice) != [c["rms_db"] for c in channels]:
                unread.append("consistent solo levels on voice %d" % voice)
            if all(wavmeasure.silent_levels(c["rms_db"], c["peak_db"]) for c in channels):
                problems.append("voice %d silent on both recorded channels" % voice)
        else:
            unread.append("voice %d's stereo solo peaks and RMS" % voice)
        pair = by_voice(levels, voice)
        if not (isinstance(pair, list) and len(pair) == 2
                and all(isinstance(v, (int, float)) and math.isfinite(v) for v in pair)):
            unread.append("voice %d's stereo solo levels" % voice)
    if not isinstance(out.get("voices_silent"), list):
        unread.append("the solo silence readings")


def halo_audio_bounds(capture):
    """Frame spans covering, and wholly inside, the CPU window for every
    possible recorder start from launch (0) to confirmed audio on disk."""
    capture = capture or {}
    try:
        ready = capture["ready_s"]
        begin, end = capture["cpu_s"]
        first, second = capture["ready_bytes"]
        last, growing = capture["end_bytes"]
        left, right = capture["frames"]
        rate = capture["rate"]
        if not (0 <= ready <= begin and end - begin >= 60 and rate > 0 and left == right
                and 0 < first < second < last < growing <= capture["file_bytes"]):
            return None
        outside = (math.floor((begin - ready) * rate), math.ceil(end * rate))
        inside = (math.ceil(begin * rate), math.floor((end - ready) * rate))
        if 0 <= outside[0] <= inside[0] < inside[1] <= outside[1] <= left:
            return outside, inside
    except (KeyError, ValueError, TypeError, OverflowError):
        pass


def halo_listen(out, unread):
    """Keep each independently readable fault in the sure interval. A
    missing channel or a passage below the dropout detector's floor
    cannot establish a clean minute."""
    if not halo_audio_bounds(out.get("audio_capture")):
        unread.append("stereo audio covering the CPU minute")
        return {}
    outside, inside = out.get("listen"), out.get("inner_listen")
    measured = {}
    for kind in ("silent", "dropouts", "zero_runs", "dropouts_measurable"):
        flag = kind in ("silent", "dropouts_measurable")
        rows = []
        for observation in (outside, inside):
            values = observation.get(kind) if isinstance(observation, dict) else None
            values = values if isinstance(values, list) and len(values) == 2 else [None, None]
            rows.append([value if (type(value) is bool if flag else type(value) is int and value >= 0)
                         else None for value in values])
        outer, inner = rows
        if None in outer or None in inner or (kind == "dropouts_measurable" and not all(outer + inner)):
            unread.append("both channels' " + kind + " in the CPU minute")
        if kind != "dropouts_measurable":
            if any(edge and not sure for edge, sure in zip(outer, inner)):
                unread.append("the time of an audio fault near the minute's edge")
            measured[kind] = inner
    return measured


def halo_playing(state):
    """Mirror's first scene: a synth voice and its two output-ring readers."""
    if not state or (state.get("name"), str(state.get("scene")), state.get("running"),
                     state.get("tour"), state.get("fading")) != ("halo", "1", "1110000", "false", "false"):
        return False
    voices = state.get("engine_voices") or []
    if len(voices) != 7 or [voice.get("type") for voice in voices[:3]] != [5, 1, 5]:
        return False
    try:
        # OSC sends these controls as float32. A printed server readback
        # may expose the representation of 0.4 as 0.40000000596046.
        readers = [struct.pack(">ff", *row) for row in state["reader_grains"]]
        if readers != [struct.pack(">ff", 0.4, 64), struct.pack(">ff", 0.5, 52)]:
            return False
    except (KeyError, TypeError, ValueError, OverflowError, struct.error):
        return False
    # The source encoding here is the engine's: 0 synth, 10 voice 1's ring.
    return (all((v.get("source"), v.get("running"), v.get("voice_synth")) == want
                for v, want in zip(voices, [(0, 1, 1), (10, 1, 0), (10, 1, 0)]))
            and all(v.get("running") == 0 and v.get("voice_synth") == 0 for v in voices[3:]))


def section7_listen(listen, problems, unread):
    """An observed fault survives a missing channel or an unread dropout detector."""
    for key in ("silent", "dropouts", "zero_runs", "dropouts_measurable"):
        values = listen.get(key)
        values = values if isinstance(values, list) else []
        flags = key in ("silent", "dropouts_measurable")
        valid = [v for v in values if (type(v) is bool if flags else type(v) is int and v >= 0)]
        if len(values) != 2 or len(valid) != 2 or (key == "dropouts_measurable" and not all(valid)):
            unread.append("both listen channels' " + key)
        if key != "dropouts_measurable" and any(valid):
            problems.append("the listen: %s %s" % (key, values))


def section7_workload(state, item):
    """The active nodes and their server controls at one measurement edge."""
    if not isinstance(state, dict) or "read_error" in state or state.get("running") != "1111111":
        return False
    voices = state.get("voices")
    if not isinstance(voices, list) or len(voices) != 7:
        return False
    def controls(node, expected):
        return isinstance(node, dict) and all(type(node.get(k)) in (int, float) and node[k] == v
                                              for k, v in expected.items())
    for index, voice in enumerate(voices):
        if (not isinstance(voice, dict) or type(voice.get("source")) is not int
                or not controls(voice.get("mix"), {"voiceMute": 0})):
            return False
        grain = voice.get("grain")
        if not controls(grain, {"gate": 1}):
            return False
        if item == "7.4" and index == 0:
            buffers = state.get("slot_buffers")
            if (not isinstance(buffers, list) or len(buffers) != 2
                    or not all(type(x) is int and x >= 0 for x in buffers) or buffers[0] == buffers[1]):
                return False
            if (voice.get("source") != 1 or voice.get("voice", "unread") is not None
                    or grain.get("def") != "strataGrainBuf"
                    or not controls(grain, {"reverseProb": 0.5, "pitchJitter": 6, "bufnumL": buffers[0],
                                            "bufnumR": buffers[1]})
                    or type(grain.get("bufFrames")) not in (int, float)
                    or not math.isfinite(grain["bufFrames"]) or grain["bufFrames"] <= 0
                    or not controls(voice["mix"], {"filterType": 2, "filterFreq": 800, "filterRes": 0.5,
                                                   "filterMix": 1})):
                return False
        elif (voice.get("source") != 0 or grain.get("def") != "strataGrainRing"
              or not controls(voice.get("voice"), {"gate": 1})
              or (item == "7.4" and not controls(grain, {"grainSize": 0.5}))):
            return False
    return True


def cm3_load(out, item):
    """7.2 to 7.4 (and 17.10) under the CM3 proxy: the standard tier and
    the 600 MHz limit both holding, norns' CPU readout under 85 %, no xrun
    over the proxy's own idle background at the same clock (the device-rig notes' Open
    findings), a listen with no silence, dropout or zero run, no unfiled console
    fault, the engine probe whole and, for 7.3, no voice silent alone,
    whatever another run measured (#1406: the step's own in-band counts
    tell #1391's part). A failure reads `fails under the proxy`, with the
    clock sweep."""
    problems, notes = [], []
    # a field the evidence lacks is a check not made (NOT YET), never a fault
    unread = [name for name, key in (("the tier", "tier"), ("the CPU limit", "cpu_limited"),
                                     ("norns' CPU readout", "jack_cpu_max"), ("the listen", "listen"),
                                     ("the engine probe", "probe")) if out.get(key) is None]
    if out.get("tier") is not None and out["tier"] != "standard":
        problems.append("the standard tier was not running (%s)" % out.get("tier"))
    if out.get("cpu_limited") is not None and not out["cpu_limited"]:
        problems.append("the 600 MHz limit was not holding")
    cpu = out.get("jack_cpu_max")
    if cpu is not None and cpu >= CPU_BOUND:
        problems.append("norns' CPU readout reached %s %% (bound %.0f %%)" % (cpu, CPU_BOUND))
    xruns = out.get("xruns")
    if "idle_control" in out:
        control = out["idle_control"] if isinstance(out["idle_control"], dict) else {}
        out = dict(out, background=None)
        if (proxy_idle(control.get("before")) and proxy_idle(control.get("after"))
                and control.get("window_s") == PROXY_IDLE_SECONDS and type(control.get("xruns")) is int
                and control["xruns"] >= 0):
            out["background"] = dict(control, mhz=600)
            notes.append("same-run idle control: %d xruns in %d s" % (control["xruns"], control["window_s"]))
        else:
            unread.append("a matched idle control")
    expected, bound = background_bound(out)
    if xruns is None:
        notes.append("its xruns not read")
    elif xruns > bound and ("idle_control" not in out or out.get("background")):
        if expected is None:
            problems.append("%d xruns in the measured window (no idle background measured)" % xruns)
        else:
            background = out["background"]
            problems.append("%d xruns in %s s against the idle background's %.1f (%d in %s s at %s MHz, Strata "
                            "loaded and its voices stopped)" % (xruns, out["window_s"], expected, background["xruns"],
                                                                background["window_s"], background.get("mhz", 600)))
    listen = out.get("listen") if isinstance(out.get("listen"), dict) else {}
    if item == "17.10":
        if "idle_control" in out or "halo_before" in out:
            listen = halo_listen(out, unread)
        for kind in ("silent", "dropouts", "zero_runs"):
            if any(listen.get(kind) or []):
                problems.append("the listen: %s %s" % (kind, listen.get(kind)))
    else:
        section7_listen(listen, problems, unread)
    if item in ("7.2", "7.4"):
        for edge in ("before", "after"):
            if not section7_workload(out.get("workload_" + edge), item):
                unread.append("the applied %s workload %s the CPU window and listen" % (item, edge))
    if item == "7.3":
        stress_observations(out, problems, unread)
    silent = out.get("voices_silent") or []
    if silent:  # never excused by another run's figure (#1406); the step's own counts tell #1391's part
        problems.append("voices silent alone: %s" % silent)
    probe = out.get("probe") or {}
    if out.get("probe") is not None and (not probe.get("engine") or probe.get("missing")):
        problems.append("the engine probe: engine %s, missing %s" % (probe.get("engine"), probe.get("missing")))
    problems += ["a console fault: " + line for line in unfiled(out.get("faults"))]
    sweep = out.get("sweep")
    sweep_text = ("; seven synth voices' xruns in 15 s by clock: %s" % ", ".join(
        "%s MHz %s" % (mhz, sweep[mhz]) for mhz in sorted(sweep, key=int))) if sweep else ""
    what = ("%s: tier %s, CPU limited %s; norns' CPU readout at most %s %% (mean %s %%) over %s s, %s xruns in it; "
            "the listen: silent %s, dropouts %s, zero runs %s%s%s; %s%s. %s" % (
                item, out.get("tier"), out.get("cpu_limited"), cpu, out.get("jack_cpu_mean"), out.get("window_s"),
                xruns, listen.get("silent"), listen.get("dropouts"), listen.get("zero_runs"),
                ("; each voice alone: %s" % out["voice_db"]) if out.get("voice_db") else "",
                ("; " + "; ".join(notes)) if notes else "", faults_text(out.get("faults"), console_gaps(out)), sweep_text, CM3_PROXY))
    if item == "17.10":
        if out.get("scene") != "halo" or out.get("window_s") != 60:
            return NOT_YET, "The requested minute of halo was not observed (scene %r). %s" % (out.get("scene"), what)
        # The historical failing record names halo and the entire minute,
        # but has no set or voice readbacks. Preserve its measured failure.
        if "idle_control" in out or any(key in out for key in ("loaded_sets", "halo_before", "halo_after")):
            loaded = out.get("loaded_sets") or []
            if not (loaded and loaded[-1] == "mirror" and halo_playing(out.get("halo_before"))
                    and halo_playing(out.get("halo_after"))):
                return NOT_YET, "Mirror's halo and both active ring readers were not confirmed across the minute. " + what
        else:
            unread.append("mirror and halo's running reader voices")
    if problems:
        if unread:
            what += " Also unmeasured: " + ", ".join(unread) + "."
        return FAILED, UNDER_PROXY + ": " + "; ".join(problems) + ". " + what
    if unread:
        return NOT_YET, "%s not read (rerun the step). %s" % (", ".join(unread), what)
    if xruns is None:
        return NOT_YET, "its xruns not read (rerun the step). " + what
    return console_status(out, PROXY), what


# ------------------------------------------- the device checks of #1377, #1380 and #1384 to #1389

def engine_times(lines):
    """Each engine change in a sclang console (the Listener's stamped
    lines): the free (`free engine:` to the new `a CroneAudioContext`) and
    the alloc (to Crone's `done loading engine`), seconds; None for a change
    that never got there (done False)."""
    out, free_at, context_at = [], None, None
    for line in lines:
        stamp, _, text = line.partition(" ")
        try:
            moment = float(stamp)
        except ValueError:
            continue
        if text.startswith("free engine:"):
            if free_at is not None:
                out.append({"free_s": None, "alloc_s": None, "done": False})
            free_at, context_at = moment, None
        elif free_at is not None and text.startswith("a CroneAudioContext") and context_at is None:
            context_at = moment
        elif free_at is not None and "done loading engine" in text:
            out.append({"free_s": round(context_at - free_at, 3) if context_at is not None else None,
                        "alloc_s": round(moment - context_at, 3) if context_at is not None else None, "done": True})
            free_at, context_at = None, None
    if free_at is not None:
        out.append({"free_s": None, "alloc_s": None, "done": False})
    return out


def spread(values):
    values = sorted(v for v in values if v is not None)
    if not values:
        return "none"
    return "median %.2f s (%.2f to %.2f, %d)" % (values[len(values) // 2], values[0], values[-1], len(values))


def reloads(out):
    """#1386/#1387: every reload's free reached `done loading engine`,
    sclang's dropped datagrams (DF20) unchanged across each, the seven mix
    stages and the persistent nodes on the server after each, no give-up
    line of a second free. A `was missing after the engine's start` line
    (the fix starting a node again) is counted, not failed. A DF20 count
    not read on either side of a reload (landing10.df20's None) is a check
    not made, NOT YET naming the reload, never "unchanged" (#1803)."""
    problems, unread = [], []
    rows = out.get("reloads") or []
    if len(rows) < out.get("count", 0):
        problems.append("%d of %d reloads ran" % (len(rows), out["count"]))
    for index, row in enumerate(rows, 1):
        before, after = row.get("df20_before"), row.get("df20_after")
        if not all(type(count) is int and count >= 0 for count in (before, after)):
            unread.append(index)
        elif after != before:
            problems.append("reload %d: DF20 %d to %d" % (index, before, after))
        for voice in row.get("missing") or []:
            problems.append("reload %d: voice %d's mix stage not on the server" % (index, voice + 1))
        if row.get("voices") != 7:
            problems.append("reload %d: %s voices" % (index, row.get("voices")))
        if row.get("nodes"):
            problems.append("reload %d: persistent nodes missing: %s" % (index, row["nodes"]))
    times = out.get("times") or []
    undone = sum(1 for t in times if not t["done"])
    # a first load with no engine running before it (no script loaded) frees nothing
    frees = len(rows) - (0 if out.get("first_had_engine", True) else 1)
    gaps = console_gaps(out)
    if (undone or len(times) < frees) and not console_gaps(out, names=("sclang",)):
        problems.append("%d frees without `done loading engine` (%d frees seen for %d reloads)"
                        % (undone + max(0, frees - len(times)), len(times), len(rows)))
    for line in out.get("unfinished_lines") or []:
        problems.append("a second free gave up: " + line[:160])
    missing = len(out.get("missing_lines") or [])
    changed = any(r.get("df20_after") != r.get("df20_before") for i, r in enumerate(rows, 1) if i not in unread)
    df20 = "rose" if changed else "not read at reload%s %s" % (
        "s" if len(unread) > 1 else "", ", ".join(str(i) for i in unread[:8])) if unread else "unchanged throughout"
    what = ("%d reloads: DF20 %s, seven stages after each, %d `was missing after the engine's start` "
            "line%s; engine free %s, alloc %s, script load %s" % (
                len(rows), df20,
                missing, "" if missing == 1 else "s", spread(t["free_s"] for t in times),
                spread(t["alloc_s"] for t in times), spread(r.get("load_s") for r in rows)))
    if gaps:
        what += "; " + "; ".join(gaps)
    if problems:
        return FAILED, "; ".join(problems[:8]) + ". " + what
    if not rows:
        return NOT_YET, "no reload ran. " + what
    if unread:
        return NOT_YET, "DF20 not read at reload%s %s: whether sclang's socket dropped datagrams there is not known " \
            "(rerun `step reloads`). %s" % ("s" if len(unread) > 1 else "", ", ".join(str(i) for i in unread[:8]), what)
    return console_status(out, PASSED), what


def reproduced_1386(out, before_seen, before_count, after=()):
    """#1386 (a mix stage missing after the engine's start): the reloads'
    stages, against how often the fault showed before the fix. A stage
    missing in the reloads, or recorded anywhere at or after the first
    reloads run (`after`: recurrences.json's lines then, the fix being on
    the device), fails. Seen before the fix (before_seen > 0), none after is
    a pass; never seen before it, none after tells fixed from unfixed no
    better than before: NOT DONE, the fix resting on the engine check (the
    device-rig notes' Open findings); before_seen None (not known) is NOT
    DONE too."""
    rows = out.get("reloads") or []
    missing = [(index, voice) for index, row in enumerate(rows, 1) for voice in row.get("missing") or []]
    what = "%d reloads, a stage missing after %d; before the fix %s of %d reloads" % (
        len(rows), len({i for i, _ in missing}), "not known" if before_seen is None else before_seen, before_count)
    if missing:
        return FAILED, "; ".join("reload %d: voice %d's mix stage not on the server" % (i, v + 1)
                                 for i, v in missing[:6]) + ". " + what
    if after:
        return FAILED, ("a mix stage missing after the fix reached the device: %s. %s" % (
            "; ".join("%s: %s (%s)" % (r.get("at"), r.get("what"), r.get("evidence") or "no evidence")
                      for r in after[:4]), what))
    if not rows:
        return NOT_YET, "no reload ran: " + what
    if before_seen is None:
        return NOT_DONE, ("how often it showed before the fix is not known (recurrences.json's #1386 lines cannot be "
                          "placed before or after the first reloads run): " + what)
    if before_seen:
        return PASSED, what
    return NOT_DONE, ("not reproduced, as before the fix (0 of %d reloads at the commit before it): %d reloads "
                      "after it with seven stages each cannot tell fixed from unfixed, so the fix rests on the "
                      "engine check (a stage withheld and recovered)" % (before_count, len(rows)))


# #1384: norns' own `clock.lua:62 ... 'resume'` line after a reload (docs/user/technical.md,
# Troubleshooting: harmless, about one reload in seven on a device; the rig's 50 reloads: 7)
RESUME_LINE = re.compile(NORNS_CLOCK + r": bad argument #1 to 'resume'")
RESUME_TRACE = re.compile(r"^\s*(stack traceback:|" + NORNS_CLOCK + r": in function 'core/clock\.resume')\s*$")
RESUME_LINES_PER_RELOAD = 0.14  # the rate measured: 7 lines in 50 reloads (L10/reloads.json)


def resume_bound(count):
    """The most of norns' own resume lines `count` reloads may show: the
    measured rate's expected count, BACKGROUND_SIGMAS of its Poisson spread
    and one (as cm3_load's background), whole lines: 15 in 50 reloads, so
    one a reload (50 in 50) fails."""
    expected = RESUME_LINES_PER_RELOAD * count
    return int(expected + BACKGROUND_SIGMAS * expected ** 0.5 + 1)


def reload_errors(faults, count, gaps=()):
    """#1384: no error line in maiden's (matron's) stream over `count`
    reloads (faults: consoles.scan's (kind, line) of matron's console),
    norns' own resume line and its own traceback lines counted apart and
    told, up to resume_bound(count) (#1410)."""
    resumes, others, after_resume = 0, [], False
    for kind, line in faults:
        if RESUME_LINE.search(line):
            resumes, after_resume = resumes + 1, True
        elif after_resume and RESUME_TRACE.match(line):
            continue
        else:
            after_resume = False
            others.append((kind, line))
    if not count:
        return NOT_YET, "no reload ran: %d error lines read" % len(faults)
    own = ("%d of norns' own `clock.lua:62 ... 'resume'` lines (harmless, documented; bound %d in %d reloads: "
           "the measured %.2f a reload and its margin)" % (resumes, resume_bound(count), count, RESUME_LINES_PER_RELOAD))
    if others:
        return FAILED, "%d error lines in matron's stream over %d reloads: %s; and %s" % (
            len(others), count, "; ".join(line[:120] for _, line in others[:3]), own)
    if resumes > resume_bound(count):
        return FAILED, "%s over %d reloads: more than the bound" % (own, count)
    if gaps:
        return NOT_YET, "; ".join(gaps) + "; " + own
    return PASSED, "no other error line in matron's stream over %d reloads; %s" % (count, own)


def backup_number(name):
    found = re.search(r"\.bak(?:\.(\d+))?$", name)
    return int(found.group(1) or 1) if found else None


def measured_gone(before, after, unreadable=None):
    """The backup that gave way, read from the contents: the first name
    (oldest first, the unreadable one left out) whose content changed;
    then whether every later one moved down a name (its content now at the
    name before), the earlier ones stayed, and a new backup took the last
    name. Returns (name or None, problems)."""
    names = sorted((n for n in before if n != unreadable), key=backup_number)
    gone = next((n for n in names[:-1] if after.get(n) != before[n]), None)
    problems = []
    if gone is None:
        return None, ["no backup's content changed"]
    later = names[names.index(gone):]
    stuck = [n for n, below in zip(later[1:], later) if after.get(below) != before[n]]
    if stuck:
        problems.append("%s did not move down a name" % ", ".join(stuck))
    if after.get(names[-1]) in before.values():
        problems.append("no new backup at %s" % names[-1])
    return gone, problems


def backups_gave_way(trials):
    """#1385: with all nine backup names taken, a factory set loads; the
    backup that gave way, measured from the contents (measured_gone), is
    the one the console line names; the later ones moved down a name, the
    live scenes landed at .bak.9, an unreadable backup stayed at its name,
    and one flash said so."""
    problems, parts = [], []
    for index, trial in enumerate(trials, 1):
        before, after = trial["before"], trial["after"]
        if not trial.get("loaded"):
            problems.append("trial %d: the set did not load" % index)
        flashes = len(trial.get("flashes") or [])
        if flashes != 1:
            problems.append("trial %d: %d flashes of `old scenes backup removed`" % (index, flashes))
        unreadable = trial.get("unreadable")
        if unreadable and after.get(unreadable) != before.get(unreadable):
            problems.append("trial %d: %s (unreadable) not kept" % (index, unreadable))
        gone, shift = measured_gone(before, after, unreadable)
        problems += ["trial %d: %s" % (index, p) for p in shift]
        if gone != trial.get("gone"):
            problems.append("trial %d: the line named %s, the contents show %s" % (index, trial.get("gone"), gone))
        last = max([backup_number(n) for n in before if backup_number(n) is not None] or [0])
        moved = ("and bak.%d to bak.%d moved down a name" % (backup_number(gone) + 1, last)
                 if gone and backup_number(gone) < last else "")
        parts.append("trial %d: by content %s gave way %s%s, %d flash" % (
            index, gone, moved, (", %s (unreadable) kept" % unreadable) if unreadable else "", flashes))
    what = "; ".join(parts)
    if problems:
        return FAILED, "; ".join(problems) + ". " + what
    if not trials:
        return NOT_YET, "no trial ran"
    return PASSED, what


# What tools/factory/device.sh prints when the behavior a check judges fails (#2146). It exits 1 for every stop,
# so these lines, never the exit, tell the causes apart. restore's own refusals of the folder it was given are what
# 17.3 and #1389 judge; any other stop of restore (the connection, a listing or REPL it could not read, a
# precondition of the tool) came before it judged the folder: a check not made, never FAILED
RESTORE_REFUSES_FOLDER = ("holds more than a first run writes", "still holds files that are not a first run's",
                          "(is there a dust/data/strata again?)")
# set-aside's fallback line, 17.9's failure, shown whatever stops the set-aside after it; no other line of
# set-aside is a behavior any check judges
SET_ASIDE_ENGINE_UNREAD = "sclang's answer about the engine could not be read"
# What device.sh's settle_engine prints only once sclang has answered the engine question readably: its line
# after the answer and the .part check, the .part refusal and failed look that come after the answer, and an
# answer read as false at every try. With no fallback line, any of them is 17.9 shown passing at the session's
# first set-aside, whatever stopped it after (#2146, second follow-up)
ENGINE_STILL_THERE = "sclang answers that the engine is still there"
SET_ASIDE_ENGINE_ANSWERED = ("the engine is freed, and no write of its is left",
                             "still holds an engine write's .part", "could not look for an engine write's .part",
                             ENGINE_STILL_THERE)


def device_sh_stopped_short(status, text, shows):
    """A device.sh exit that stopped before the behavior under test showed:
    non-zero, or no exit at all (None: it timed out or could not start),
    with none of the lines `shows` in its text (#2146)."""
    return status != 0 and not any(line in (text or "") for line in shows)


def restore_after_sets(out):
    """#1389: device.sh restore, after a set-aside session that loaded four
    sets, accepts the folder (the backups the loads made removed by name)
    and puts the data folder back as it was. The kept folders left need an
    observed listing (a list), as 17.3's `restore` does (#1583, #1804). A
    restore that stopped before it judged the folder is NOT YET (#2146)."""
    if device_sh_stopped_short(out.get("status"), out.get("text"), RESTORE_REFUSES_FOLDER):
        return NOT_YET, ("device.sh restore stopped (%s) before it judged the folder, so #1389 was not checked: "
                         "%s (close the window with `step restore`, which judges 17.3 only for the window `step "
                         "first_run` opened, then rerun `step backups_and_restore`)" % (
                             "no exit status" if out.get("status") is None else "exit %s" % out.get("status"),
                             " ".join((out.get("text") or "").split())[-300:]))
    problems = []
    if out.get("status") is not None and out.get("status") != 0:
        problems.append("restore refused (%s): %s" % (out.get("status"), (out.get("text") or "")[-200:]))
    kept = out.get("kept_left")
    if isinstance(kept, list) and kept:
        problems.append("a kept folder left: %s" % kept)
    before, restored = out.get("sums_before") or {}, out.get("sums_restored")
    # checksums not read after the restore (a read that raised, #2146): nothing compared, NOT YET below
    changed = [] if restored is None else sorted(
        k for k in set(before) | set(restored) if before.get(k) != restored.get(k))
    if changed:
        problems.append("files differ from before set-aside: %s" % ", ".join(
            "%s: %s then %s" % (k, before.get(k), restored.get(k)) for k in changed[:6]))
    what = "restore after %s: removed %s; the data folder %s" % (
        ", ".join(out.get("sets") or []), ", ".join(out.get("removed") or []) or "nothing listed",
        "as before set-aside (%d files)" % len(before) if not changed else "changed")
    if problems:
        return FAILED, "; ".join(problems) + ". " + what
    if not isinstance(kept, list):
        return NOT_YET, "kept folder directory not read (rerun `step backups_and_restore`). " + what
    if not before:
        return NOT_YET, "no checksums of the data folder from before set-aside: nothing compared. " + what
    if restored is None:
        return NOT_YET, ("no checksums of the data folder after the restore, so nothing compared (rerun `step "
                         "backups_and_restore`). " + what)
    return PASSED, what


def soak_crash(summary):
    """#1386/#1387's soak after a reload: no collector error or crash (one
    pid each, no fault line, filed or not: a collector error is a fault
    line), over SOAK_MINUTES (a shorter soak, or one whose length is not
    recorded, is NOT YET); its xruns are #1388's, told, not judged."""
    problems, unread, pid_text = soak_pids(summary)
    problems += ["a console fault: %s" % fault[-1][:160] for fault in summary.get("faults") or []]
    length_text, short = soak_minutes(summary)
    _, xrun_text, _ = soak_xruns(summary)
    what = "%s after a reload: %s; %s (#1388, not judged here)" % (length_text, pid_text, xrun_text)
    if console_gaps(summary):
        what += "; " + "; ".join(console_gaps(summary))
    if problems:
        return FAILED, "; ".join(problems[:6]) + ". " + what
    if unread:
        return NOT_YET, "the pids of %s not read: whether a process restarted is not known. %s" % (
            ", ".join(unread), what)
    if short:
        return NOT_YET, "not yet: %s (rerun `step soak_after_reload %g`). %s" % (short, SOAK_MINUTES, what)
    return console_status(summary, PASSED), what


PIXEL_STATES = {
    "#1377": ("MAIN synth",),
    "#1380": ("MAIN synth", "SCENES bank 1", "SEQ cleared", "BUFFER"),
}
PIXEL_MAIN_GAP = 4  # MAIN's intended type-to-source gap (pages/main.lua)


def pixel_bounds(box):
    if not isinstance(box, list) or len(box) != 4 or any(type(value) is not int for value in box):
        return False
    x0, y0, x1, y1 = box
    return 0 <= x0 <= x1 < screens.WIDTH and 0 <= y0 <= y1 < screens.HEIGHT


def pixel_counts(result):
    """Read the measured differences, or None for incomplete evidence."""
    if not isinstance(result, dict):
        return None
    count, regions, flagged = (result.get(key) for key in ("explained_pixels", "unexplained", "flagged"))
    if type(count) is not int or not 0 <= count <= screens.WIDTH * screens.HEIGHT:
        return None
    if not isinstance(regions, list) or not isinstance(flagged, list):
        return None
    for region in regions:
        if not isinstance(region, dict) or not pixel_bounds(region.get("box")) or "known" not in region:
            return None
        x0, y0, x1, y1 = region["box"]
        pixels = region.get("pixels")
        if type(pixels) is not int or not 0 < pixels <= (x1 - x0 + 1) * (y1 - y0 + 1):
            return None
    if flagged != [region for region in regions if region["known"] is None]:
        return None
    if count + sum(region["pixels"] for region in regions) > screens.WIDTH * screens.HEIGHT:
        return None
    return count, regions


def pixel_layout_check(issue, checks):
    """One issue's direct reading from the frame, with its expected state."""
    if issue == "#1377":
        gap = checks.get("type_name_gap")
        if not isinstance(gap, dict) or gap.get("state") != "MAIN synth":
            return None, "MAIN resonator type-to-source gap unread"
        name, source = gap.get("name_right"), gap.get("source_left")
        if any(type(x) is not int or not 0 <= x < screens.WIDTH for x in (name, source)):
            return None, "MAIN resonator type-to-source gap unread"
        columns = source - name - 1
        levels = gap.get("intervening_levels")
        if (not isinstance(levels, list) or len(levels) != max(0, columns)
                or any(type(level) is not int or not 0 <= level <= 15 for level in levels)):
            return None, "MAIN resonator type-to-source columns unread"
        clear = next((index for index, level in enumerate(levels) if level != 0), len(levels))
        return clear == columns and clear >= PIXEL_MAIN_GAP, (
            "MAIN type-to-source gap: %d consecutive dark columns across %d (%d needed)"
            % (clear, columns, PIXEL_MAIN_GAP))
    box = checks.get("scenes_box_closed")
    if not isinstance(box, dict) or box.get("state") != "SCENES bank 1" or not pixel_bounds(box.get("bounds")):
        return None, "SCENES cursor edges unread"
    x0, y0, x1, y1 = box["bounds"]
    if box["bounds"] != list(screens.SCENES_CURSOR):
        return None, "SCENES cursor bounds do not identify slot 1"
    lit = box.get("lit")
    lengths = [x1 - x0 + 1, x1 - x0 + 1, y1 - y0 + 1, y1 - y0 + 1]
    if (not isinstance(lit, list) or len(lit) != len(lengths)
            or any(type(value) is not int or not 0 <= value <= size for value, size in zip(lit, lengths))):
        return None, "SCENES cursor edges unread"
    clear = box.get("clear_inside")
    expected_clear = y1 - y0 - 1
    if type(clear) is not int or not 0 <= clear <= expected_clear:
        return None, "SCENES cursor interior unread"
    return lit == lengths and clear == expected_clear, (
        "SCENES cursor edge pixels (top, bottom, left, right) %s of %s, clear inside %d of %d"
        % (lit, lengths, clear, expected_clear))


def pixel_call_check(state, reading):
    """An independent draw's comparison, or None when a call log is unread."""
    if not isinstance(reading, dict) or reading.get("state") != state or "first_difference" not in reading:
        return None
    device, stub, difference = (reading.get(key) for key in ("device", "stub", "first_difference"))
    if any(type(count) is not int or count <= 0 for count in (device, stub)):
        return None
    if difference is None:
        return True if device == stub else None
    if type(difference) is int and 1 <= difference <= max(device, stub):
        return False
    return None


def flagged_mark_points(region, covered):
    """Exact region members inside the paint box, where the capture identifies them."""
    x0, y0, x1, y1 = region["box"]
    area = (x1 - x0 + 1) * (y1 - y0 + 1)
    count = region["pixels"]
    if "mark_points" not in region:
        # Older captures kept only the count. A full region contains every point in its box.
        return covered if area == count else None
    points = region["mark_points"]
    if not isinstance(points, list) or len(points) > len(covered):
        return None
    if any(not isinstance(p, list) or len(p) != 2 or any(type(v) is not int for v in p) for p in points):
        return None
    members = set(map(tuple, points))
    if len(members) != len(points) or not members <= covered or not 0 <= count - len(members) <= area - len(covered):
        return None
    return members


def pixel_mark(proof):
    """Read a visible paint change at the box that the comparison also detected."""
    counts = pixel_counts(proof)
    if counts is None:
        return None
    if not any(counts):
        return False
    mark = proof.get("mark")
    if not isinstance(mark, dict):
        return None
    before, after, render = (mark.get(key) for key in ("before", "after", "render"))
    if any(not isinstance(row, list) or len(row) != 24 or
           any(type(v) is not int or not 0 <= v <= 15 for v in row) for row in (before, after, render)):
        return None
    if not all(v == 15 for v in after):
        return False
    explained, regions = counts
    if sum(a != r for a, r in zip(after, render)) > explained + sum(region["pixels"] for region in regions):
        return None
    left, top, right, bottom = screens.MARK_BOX
    box = [(x, y) for y in range(top, bottom + 1) for x in range(left, right + 1)]
    differences = {p for p, b, r in zip(box, after, render) if b != r}
    painted = {p for p, a, b, r in zip(box, before, after, render) if a == r and a < b}
    unread = False
    for region in proof["flagged"]:
        x0, y0, x1, y1 = region["box"]
        covered = {(x, y) for x, y in box if x0 <= x <= x1 and y0 <= y <= y1}
        if covered & painted:
            members = flagged_mark_points(region, covered)
            if members is None or not members <= differences:
                unread = True
            elif members & painted:
                return True
    return None if unread else False


def pixel_exact(results_by_state, proof=None, issue=None, checks=None):
    """Judge only measured frames, the marked control, and independent
    drawing and geometry evidence for the named issue's required states."""
    problems, owed, parts, measured = [], [], [], []
    marked = pixel_mark(proof)
    if marked is None:
        owed.append("marked frame, paired box readings or flagged pixel locations unread")
    elif not marked:
        problems.append("the comparison is blind to the injected box: no newly painted pixel was flagged")
    else:
        measured.append("the comparison detected the injected box at (100,52)")
    results = results_by_state if isinstance(results_by_state, dict) else {}
    required = PIXEL_STATES.get(issue, tuple(results))
    for state in required:
        counts = pixel_counts(results.get(state))
        if counts is None:
            owed.append(state + " comparison unread")
            continue
        explained, regions = counts
        if explained or regions:
            problems.append("%s: %d pixels a known shift explains, %d region%s (%s)" % (
                state, explained, len(regions), "" if len(regions) == 1 else "s",
                ", ".join(str(r["known"]) for r in regions) or "none"))
        else:
            parts.append(state)
    if not required:
        owed.append("no page state compared")
    if issue in PIXEL_STATES:
        checks = checks if isinstance(checks, dict) else {}
        layout, detail = pixel_layout_check(issue, checks)
        if layout is None:
            owed.append(detail)
        elif layout:
            measured.append(detail)
        else:
            problems.append(detail)
        call_checks = checks.get("stub_calls_equal")
        call_checks = call_checks if isinstance(call_checks, dict) else {}
        matched = []
        for state in required:
            equal = pixel_call_check(state, call_checks.get(state))
            if equal is None:
                owed.append(state + " independent stub calls unread")
            elif equal:
                matched.append(state)
            else:
                problems.append(state + " independent stub calls differ")
        if matched:
            measured.append("independent stub calls match: " + ", ".join(matched))
    what = "; ".join(["pixel for pixel: " + (", ".join(parts) or "none"), *measured])
    if owed:
        what += "; owed: " + ", ".join(owed)
    if problems:
        return FAILED, "; ".join(problems) + ". " + what
    return (NOT_YET if owed else PASSED), what


LATE_SILENT_DB = -70.0  # late.py's floor: a level under it is silence
LATE_MATCH_DB = 6.0  # a late start this far under its mode's control (started once loaded) fails


def with_restore_status(judge_audio):
    """Keep the measured result and identify a player cleanup that is still due."""
    @wraps(judge_audio)
    def judge(out):
        result, detail = judge_audio(out)
        if isinstance(out, dict):
            for stage in ("acquisition", "restore", "console"):
                error = out.get(stage + "_error")
                if error:
                    detail += "; " + stage + ": " + str(error)
                    if result != FAILED:
                        result = NOT_YET
        return result, detail
    return judge


@with_restore_status
def late_load_start(out):
    if not isinstance(out, dict):
        return NOT_YET, "unrecognized late reader evidence"
    if out.get("schema") in (2, 3):
        result, detail = late_reader_trials(out)
        if out.get("action_error"):
            detail += "; action: " + str(out["action_error"])
            if result != FAILED:
                result = NOT_YET
        faults = out.get("faults")
        if not isinstance(faults, list) or not all(isinstance(fault, (list, tuple)) and len(fault) == 3
                                                  and isinstance(fault[2], str) for fault in faults):
            return (FAILED if result == FAILED else NOT_YET), detail + "; console faults unread"
        if unfiled(faults):
            result = FAILED
        return console_status(out, result), detail + "; " + faults_text(faults, console_gaps(out))
    trials, proof = out.get("trials"), out.get("proof")
    if ("schema" not in out and isinstance(trials, list) and trials
            and isinstance(proof, dict) and late_number(proof.get("after_db"))
            and all(isinstance(trial, dict) and isinstance(trial.get("mode"), str)
                    and "status_at_start" in trial and late_number(trial.get("after_db"))
                    and (trial.get("before_db") is None or late_number(trial["before_db"]))
                    for trial in trials)):
        return late_load_start_legacy(out)
    return NOT_YET, "unrecognized or incomplete late reader evidence"


def late_load_start_legacy(out):
    """Keep the observations from the old load-and-start check auditable."""
    problems, unforced, parts = [], [], []
    trials = out.get("trials") or []
    controls = {trial["mode"]: trial for trial in trials if trial.get("control")}
    for trial in trials:
        if trial.get("before_db") is not None and trial["before_db"] >= LATE_SILENT_DB:
            problems.append("%s%s: something sounded before the voice started (%.1f dB)" % (
                trial["mode"], " (control)" if trial.get("control") else "", trial["before_db"]))
        if trial.get("control"):
            parts.append("%s started once loaded: %.1f dB" % (trial["mode"], trial["after_db"]))
            continue
        if trial.get("status_at_start") not in ("loading", "empty", "zeroed"):
            unforced.append("%s: the slot read %s at the start" % (trial["mode"], trial.get("status_at_start")))
            continue
        if trial.get("silent"):
            problems.append("%s: silent after the length arrived (%.1f dB)" % (trial["mode"], trial.get("after_db")))
        control = controls.get(trial["mode"])
        if control and not trial.get("silent") and control["after_db"] - trial["after_db"] > LATE_MATCH_DB:
            problems.append("%s: %.1f dB under the same voice started once its slot had loaded" % (
                trial["mode"], control["after_db"] - trial["after_db"]))
        parts.append("%s: started while the slot read %s, %.1f dB after the length arrived" % (
            trial["mode"], trial["status_at_start"], trial.get("after_db")))
    what = "; ".join(parts) or "no trial"
    proof = out.get("proof")
    if proof is None or proof.get("after_db") is None or proof["after_db"] >= LATE_SILENT_DB:
        problems.append("the measure is blind: a voice on a slot left empty measured %s dB" % (
            proof and proof.get("after_db")))
    else:
        what += "; a voice on a slot left empty measured %.1f dB" % proof["after_db"]
    if problems:
        return FAILED, "; ".join(problems) + ". " + what
    if unforced or not [trial for trial in trials if not trial.get("control")]:
        return NOT_DONE, "the timing was not forced (%s). %s" % ("; ".join(unforced) or "no trial", what)
    return NOT_YET, ("measured: a late start sounds: %s; not measured: the issue's window (no correlated zero report, "
                     "reader start or length report), Lua's pass against the engine's scan, and a one shot running out" % what)


LATE_SAMPLE_S = (0.25, 0.75, 1.25, 1.75, 2.35, 2.8)
LATE_SAMPLE_SLACK_S = 0.075  # quarter tones are 0.5 s apart, read near the middle
LATE_PHASE_SLACK = 0.08  # about 160 ms of a pass, including block and marker placement
LATE_LENGTH_S = 2.0
LATE_GRAIN_DENSITY = 100
LATE_MODES = ("wrap", "one shot")
# Multiples of the grain cadence keep the held reader's tone identifiable.
LATE_TONES_HZ = (400, 700, 1100, 1500)
LATE_TONE_SLACK_HZ = 25
LATE_HELD_WINDOW_MS = 50  # five grains at the 100 Hz control cadence
LATE_PRE_ROLL_WINDOW_MS = 50  # five grains at the same cadence during the helper's pre-roll


def late_number(value):
    try:
        return type(value) in (int, float) and math.isfinite(value)
    except OverflowError:
        return False


def late_tone_quarter(hz):
    if not late_number(hz):
        return None
    return next((quarter for quarter, expected in enumerate(LATE_TONES_HZ) if abs(hz - expected) <= LATE_TONE_SLACK_HZ), None)


def late_slot_report(raw, load, seconds):
    """The signed bufferState value for slot 8 (zero-based 7)."""
    return abs(abs(raw) - (load % 7 * 9 + 7) * 1000 - seconds) < 0.01


def late_reader_measure(trial, primed=False):
    """Check that each phase sample has a matching reader and audio mark.

    The six samples are taken on Lua's clock; their device-side receipts
    put each in the WAV independently of load latency and recorder startup.
    A loaded control has the same data except for the zero report.
    """
    lua, engine, audio = (trial[k] for k in ("lua", "engine", "audio"))
    mode, kind = trial["mode"], trial["kind"]
    one_shot = mode == "one shot"
    gap, empty, held = kind == "gap", kind == "empty", kind == "held"
    duration = 0 if empty else LATE_LENGTH_S
    lua_t, start_seconds, initial_phase, waiting, lua_load, source, lua_mode = lua["start"]
    sc_t, sc_load, start_frames, reader, slot, sc_mode, speed, position, density, pitch = engine["start"]
    if not all(math.isfinite(value) for value in (*engine["start"], lua_t, start_seconds, initial_phase, lua_load)):
        return "non-finite reader start", None
    expected_mode = (3, 2) if one_shot else (1, 0)
    if (lua_mode, sc_mode) != expected_mode or (source, slot, speed, position, density, pitch) != (9, 8, 1, 0, LATE_GRAIN_DENSITY, 1):
        return "scan or source readback differs", None
    if (start_seconds, waiting) != (0 if gap or empty else duration, gap or empty) or not reader or reader < 1:
        return "the expected reader was not observed at start", None
    if sc_load != lua_load or (start_frames == 0) != (gap or empty):
        return "actual engine start did not match the observed load and window", None
    if not empty:
        length_t, length_raw, length_phase = lua["length"]
        if not (math.isfinite(length_t) and math.isfinite(length_phase) and late_slot_report(length_raw, lua_load, duration)):
            return "no following length for this load", None
    else:
        length_t, length_phase = lua_t, 0
    if gap:
        zero_t, zero_raw = lua["zero"]
        if not zero_t <= lua_t < length_t or not late_slot_report(zero_raw, lua_load, 0):
            return "no matching zero, in-handler start, and length in order", None
        if primed:
            load = engine.get("load")
            if not isinstance(load, list) or len(load) != 8 or not all(late_number(value) for value in load):
                return "no engine observation of the primed reload", None
            load_time, number, before, after, helper, helper_source, muted, previous = load
            if not (load_time < sc_t and number == sc_load and before > 0 and after == 0
                    and helper > 0 and helper != reader and helper_source == slot and muted == 1 and previous == 0):
                return "no separate muted reader at the reload before the first zero-frame start", None
    elif lua_t < length_t:
        return "the loaded control began before its length", None
    if held:
        held_at, held_node = engine["held"]
        if held_node != reader or not sc_t < held_at < engine["samples"][0][1]:
            return "no matching held-reader injection", None

    token = trial["token"]
    if not token or lua["token"] != token or engine["token"] != token or audio["wav"] != "late/%s.wav" % token:
        return "no WAV tied to this trial", None
    marks, frequencies = audio["marks_s"], audio["frequencies_hz"]
    count = len(LATE_SAMPLE_S)
    if len(marks) != count + 1 or len(frequencies) != count or any(len(side["samples"]) != count for side in (lua, engine, audio)):
        return "missing audio marks, frequencies or phase samples", None
    if marks[0] < 0.5 or not all(math.isfinite(value) for value in (*marks, audio["before_db"], audio["tail_db"])):
        return "invalid audio marks or levels", None
    origin = length_t if gap else lua_t
    problems, levels = [], []
    if abs(initial_phase) > LATE_PHASE_SLACK or abs(length_phase) > LATE_PHASE_SLACK:
        problems.append("Lua's pass had moved before it could scan")
    if gap and primed:
        pre_roll = audio.get("pre_roll_db")
        if not isinstance(pre_roll, list) or len(pre_roll) != 2 or not all(late_number(db) for db in pre_roll):
            return "no complete stereo pre-roll measurement", None
        if max(*pre_roll, audio["before_db"]) >= LATE_SILENT_DB:
            return "the preloaded reader was not silent on both channels before the first start", None
    if audio["before_db"] >= LATE_SILENT_DB:
        problems.append("the pre-roll was audible")
    if held:
        rate, windows = audio.get("sample_rate_hz"), audio.get("window_levels_db")
        if type(rate) is not int or rate < 44100 or not isinstance(windows, list):
            return "missing held-reader audio window coverage", None
        width = int(rate * LATE_HELD_WINDOW_MS / 1000)
        span = round(marks[-1] * rate) + rate // 10 - round(marks[1] * rate)
        expected_windows = (span + width - 1) // width
        if expected_windows < 1 or len(windows) != expected_windows or not all(late_number(db) for db in windows):
            return "incomplete held-reader audio window coverage", None
        quietest = min(windows)
        if quietest < LATE_SILENT_DB:
            problems.append("the held reader had a quiet %d ms window (%.1f dB)" % (LATE_HELD_WINDOW_MS, quietest))
    observations = zip(LATE_SAMPLE_S, lua["samples"], engine["samples"], audio["samples"], frequencies)
    for i, (target, lrow, erow, arow, hz) in enumerate(observations, 1):
        li, lt, phase, finished, seconds = lrow
        ei, et, frames, rate, node = erow
        ai, level, tone = arow
        if not all(math.isfinite(value) for value in (lt, phase, et, frames, rate, level)):
            return "non-finite reader sample", None
        if (li, ei, ai) != (i, i, i) or rate <= 0 or frames != rate * duration or seconds != duration or node != reader:
            return "slot length, reader identity or sample number changed", None
        if not (et > sc_t and marks[i] > marks[i - 1]
                and abs((marks[i] - marks[0]) - (et - sc_t)) <= LATE_SAMPLE_SLACK_S
                and abs((lt - origin) - target) <= LATE_SAMPLE_SLACK_S
                # Starting at voiceOn keeps the measured zero-to-length wait
                # and any delay before the first sample in the comparison.
                and abs((lt - lua_t) - (et - sc_t)) <= LATE_SAMPLE_SLACK_S):
            return "the WAV marks or device samples do not correlate", None
        if kind in ("loaded", "held") and start_frames != frames:
            return "the loaded control started at a different length", None
        over = one_shot and target > duration
        expected_phase = (lt - origin) / LATE_LENGTH_S if not empty else 0
        if not one_shot:
            expected_phase %= 1
        if abs(phase - expected_phase) > LATE_PHASE_SLACK or finished != (over and not empty):
            problems.append("Lua progress disagreed at sample %d" % i)
        silent = level < LATE_SILENT_DB
        quarter = late_tone_quarter(hz)
        if silent:
            if hz is not None or tone is not None:
                return "a silent sample reported a frequency or quarter", None
        elif quarter is None or type(tone) is not int or tone != quarter:
            return "an audible sample had no frequency matching its reported quarter", None
        if held:
            if silent or quarter != 0:
                problems.append("the held reader did not sound in the first quarter at sample %d" % i)
        elif empty or over:
            if not silent:
                problems.append("the engine was still audible at sample %d" % i)
        elif silent:
            problems.append("the engine was silent at sample %d" % i)
        elif not (quarter / 4 - LATE_PHASE_SLACK <= phase <= (quarter + 1) / 4 + LATE_PHASE_SLACK):
            problems.append("engine tone and Lua phase disagreed at sample %d" % i)
        levels.append(level)
    if (audio["tail_db"] < LATE_SILENT_DB) != (empty or one_shot and not held):
        problems.append("the observed tail disagreed with the scan mode")
    return None, {"problems": problems, "levels": levels}


def late_reader_trials(out):
    needed = {(mode, kind) for mode in LATE_MODES for kind in ("gap", "loaded")}
    needed |= {("wrap", "empty"), ("one shot", "held")}
    run, trials = out.get("run") or {}, out.get("trials") or []
    if not isinstance(run, dict) or not run.get("commit") or not run.get("date") or not out.get("source_wav"):
        return NOT_YET, "no run provenance or source WAV for the late reader trials"
    if not isinstance(trials, list):
        return NOT_YET, "unrecognized late reader trials"
    incomplete = None
    # An unread trial still claims its mode, kind and token. Check identity before
    # measurements so a later duplicate cannot lend its sibling a verdict.
    identities = []
    for trial in trials:
        row = trial if isinstance(trial, dict) else {}
        mode, kind, token = (row.get(field) for field in ("mode", "kind", "token"))
        key = (mode, kind) if isinstance(mode, str) and isinstance(kind, str) else None
        identities.append((key, token if isinstance(token, str) and token else None))
    key_counts = Counter(key for key, _ in identities)
    token_counts = Counter(token for _, token in identities)
    measured = {}
    for trial, (key, token) in zip(trials, identities):
        if key not in needed or not token or key_counts[key] != 1 or token_counts[token] != 1:
            incomplete = "unmatched or repeated late reader trial"
            continue
        try:
            reason, result = late_reader_measure(trial, primed=out.get("schema") == 3)
        except (KeyError, TypeError, ValueError, IndexError, OverflowError):
            incomplete = "missing or unreadable late reader evidence"
            continue
        if reason:
            incomplete = "%s %s: %s" % (*key, reason)
            continue
        measured[key] = result
    problems = ["%s %s: %s" % (*key, ", ".join(result["problems"])) for key, result in measured.items()
                if result["problems"]]
    if set(measured) != needed:
        incomplete = incomplete or "the two modes and all late reader controls are required"

    for mode in LATE_MODES:
        if (mode, "gap") not in measured or (mode, "loaded") not in measured:
            continue
        gap, control = (measured[(mode, kind)]["levels"] for kind in ("gap", "loaded"))
        if max(abs(a - b) for a, b in zip(gap[:4], control[:4])) > LATE_MATCH_DB:
            problems.append("%s: the gap reader differed from the loaded control by more than %.1f dB" % (mode, LATE_MATCH_DB))
    if problems:
        return FAILED, "; ".join(problems)
    if incomplete:
        return NOT_YET, incomplete
    return PASSED, ("both readers started on their load's zero report at zero engine frames; the WAV's marked quarter tones "
                    "followed Lua across 2 s; the one shot exhausted and wrap continued; empty and held controls proved the measure")


def take_rows(timeline):
    """A take's timeline rows when every one is read (t, recording,
    status, seconds), else None."""
    rows = timeline if isinstance(timeline, list) else []
    if all(isinstance(row, dict) and late_number(row.get("t")) and type(row.get("recording")) is bool
           and isinstance(row.get("status"), str) and late_number(row.get("seconds")) for row in rows):
        return rows
    return None


def late_take_control(control):
    """#1382's control, the same take with sclang not held (#1802): None
    when it proves the hold, i.e. it started in time (its first settle
    is the loaded take, never shown recording after it) and ended loaded
    with audio; else (verdict, why): NOT YET with nothing read, FAILED for
    a take that never ended, lost its audio or settled before its report."""
    if not isinstance(control, dict):
        return NOT_YET, "no control take (sclang not held) recorded"
    timeline = control.get("timeline")
    if not isinstance(timeline, list) or not timeline:
        return NOT_YET, "the control take (sclang not held) recorded no timeline"
    rows = take_rows(timeline)
    if rows is None:
        return NOT_YET, "the control take's timeline is unreadable"
    settled = next((index for index, row in enumerate(rows) if not row["recording"]), None)
    last = rows[-1]
    if settled is None:
        return FAILED, "the control take (sclang not held) never ended: still recording at %.1f s" % last["t"]
    if last["recording"] or last["status"] != "loaded" or not last["seconds"] > 0:
        return FAILED, "the control take (sclang not held) did not end loaded with audio (%s, %s s at %.1f s)" % (
            last["status"], last["seconds"], last["t"])
    if rows[settled]["status"] != "loaded" or any(row["recording"] for row in rows[settled:]):
        return FAILED, "the hold is not shown to be what made the take late (its control settled too)"
    return None


def late_take(out):
    """#1382: a replace take the engine starts late (sclang held busy past
    the take's length and its fallback): the slot settles, then the late
    `recording` report shows it recording, and it ends loaded with audio.
    A take shown recording again before any settle started in time: the
    timing was not forced (NOT DONE). Its control proves the hold only by
    starting in time and ending loaded with audio (late_take_control)."""
    timeline = out.get("timeline") or []
    settled = next((row for row in timeline if not row["recording"]), None)
    shown = next((row for row in timeline if settled and row["t"] > settled["t"] and row["recording"]), None)
    last = timeline[-1] if timeline else None
    if settled is None or (shown is None and settled["status"] == "loaded"):
        return NOT_DONE, ("the take was never settled before its report (the engine started it in time): the timing "
                          "was not forced; sclang held %.1f s, take %.1f s" % (out.get("blocked_s", 0),
                                                                              out.get("duration_s", 0)))
    if shown is None:
        return FAILED, "settled at %.1f s (%s) and never shown recording after it" % (settled["t"], settled["status"])
    if not last or last["recording"] or last["status"] != "loaded" or not last["seconds"]:
        return FAILED, ("settled at %.1f s, shown recording at %.1f s, but it did not keep its audio (%s, %s s at "
                        "%.1f s)" % (settled["t"], shown["t"], last and last["status"], last and last["seconds"],
                                     last and last["t"]))
    last = next(row for row in timeline if row["t"] > shown["t"] and not row["recording"])
    what = ("sclang held %.1f s past a %.1f s replace take: settled at %.1f s, shown recording at %.1f s, "
            "loaded %.1f s at %.1f s" % (out.get("blocked_s", 0), out.get("duration_s", 0), settled["t"],
                                         shown["t"], last["seconds"], last["t"]))
    unproved = late_take_control(out.get("control"))
    if unproved:
        return unproved[0], "%s. %s" % (unproved[1], what)
    return PASSED, what + "; without the hold the same take was never settled before its report"


# ---------------------------------------------------------------- section 4

SERIES_MARGIN_DB = 15.0  # the held pitch's own partials over the retuned pitch's (section4.series_levels)
HOLD_RATIO = 1.05  # a frozen buffer voice's window pitches within 5 % of each other
MOVE_RATIO = 1.2  # its control (unfrozen, scanning a sweep) moves at least this much
SPECTRAL_LEVEL_DB = 2.0  # a spectral hold's level held within this when the voice's amp falls 15.6 dB
BUZZ_DB = -20.0  # an amplitude modulation line (wavmeasure.am_line, 15-80 Hz) above this is a buzz (10 % deep)
BUZZ_PROOF_HZ = 40.0  # section4.BUZZ: the 10 % buzz injected on the spectral hold
BUZZ_STEP_HZ = 0.25  # the AM search spacing and the tolerance on the injected frequency
BUZZ_LINE_DB = 15.0  # a modulation line standing this far over the spectrum around it (am_prominence) is a buzz


FLOOR_BUZZ = -150.0


def series_margin(levels):
    if isinstance(levels, dict) and all(late_number(levels.get(k)) for k in ("f1_db", "f2_db")):
        return levels["f1_db"] - levels["f2_db"]
    return None


SPECTRAL_ONLY_RATIO = 1.05  # a spectral freeze on a sweep: its window pitches within 5 % (it holds one spectrum)
SPECTRAL_HOLD_MOVES = 1.2  # the same sweep frozen in hold mode replays its ring: its pitches move at least this


SPECTRAL_TRIALS = 3  # independently frozen sweeps
PITCH_WINDOWS = 4  # full seconds in a 6 s take after the recorder's 1.5 s start allowance


def audible_windows(levels):
    return (isinstance(levels, list) and len(levels) >= PITCH_WINDOWS
            and all(late_number(db) and db >= LATE_SILENT_DB for db in levels))


@with_restore_status
def freeze_hold(out):
    """4.1: a synth voice frozen at f1 and retuned to f2 still sounds f1:
    the partials only f1 has stand SERIES_MARGIN_DB over those only f2 has
    (its unfrozen control the other way); a buffer voice frozen on a sweep
    holds its pitch (its unfrozen control moves); no clicks. On high, the
    spectral half is judged only with the mode read back as spectral and a
    test only spectral passes (`only_spectral`: on a sweep, spectral holds
    one spectrum while hold mode replays its ring, which moves); without
    them the row is NOT YET with the spectral figures told (the device-rig notes'
    Open findings: a level that holds when the amp falls cannot tell spectral from hold,
    the amp being applied before the ring)."""
    def record(value):
        return value if isinstance(value, dict) else {}

    def number(value):
        return value if late_number(value) else None

    def measured_pair(value):
        return isinstance(value, (list, tuple)) and len(value) == 2 and all(late_number(x) for x in value)

    def click_count(value):
        return type(value) is int and value >= 0

    problems, parts, pending = [], [], []
    out = record(out)
    f1, f2 = number(out.get("f1")), number(out.get("f2"))
    if f1 is None or f2 is None:
        pending.append("the commanded synth frequencies were unread")
    synth, buffer = record(out.get("synth")), record(out.get("buffer"))
    margins = {}
    for name in ("frozen", "control"):
        margin = series_margin(synth.get(name))
        if margin is None:
            pending.append("the synth %s partials were unread" % name)
        else:
            margins[name] = margin
    held, moved = margins.get("frozen"), margins.get("control")
    if held is not None and moved is not None and f1 is not None and f2 is not None:
        parts.append("synth voice frozen at %g Hz then retuned to %g Hz: %g Hz's own partials %.1f dB over %g Hz's "
                     "(unfrozen: %.1f dB)" % (f1, f2, f1, held, f2, moved))
    else:
        parts.extend("synth %s partials margin %.1f dB" % pair for pair in margins.items())
    if held is not None and held < SERIES_MARGIN_DB:
        problems.append("the frozen synth voice did not hold")
    if moved is not None and moved > -SERIES_MARGIN_DB:
        problems.append("the measure is blind: the unfrozen control did not follow the retune")
    if not all(audible_windows(buffer.get(key)) for key in ("frozen_fft_db", "control_fft_db")):
        pending.append("the buffer hold and control each need four audible 1 s windows")
    frozen, control = number(buffer.get("frozen_ratio")), number(buffer.get("control_ratio"))
    if frozen is not None and control is not None:
        parts.append("buffer voice frozen on a sweep: its 1 s pitches within x%.3f (unfrozen: x%.2f)" % (frozen, control))
    else:
        pending.append("the buffer pitch ratio was unread")
    if frozen is not None and frozen > HOLD_RATIO:
        problems.append("the frozen buffer voice did not hold")
    if control is not None and control < MOVE_RATIO:
        problems.append("the measure is blind: the unfrozen buffer voice did not move")
    observed_clicks = [part["clicks"] for part in (synth, buffer) if click_count(part.get("clicks"))]
    if observed_clicks:
        clicks = sum(observed_clicks)
        parts.append("%d click%s" % (clicks, "" if clicks == 1 else "s"))
        if clicks:
            problems.append("clicks in the holds")
    if len(observed_clicks) != 2:
        pending.append("incomplete click readings from the synth and buffer holds")
    spectral = out.get("spectral")
    if spectral is not None and not isinstance(spectral, dict):
        pending.append("the spectral run was unread")
    elif not spectral:
        if out.get("tier") == "standard":
            parts.append("no spectral freeze on standard")
        else:
            pending.append("the spectral run or the standard tier needs to be observed")
    elif "only_spectral" not in spectral:
        told = ["its level moved %s dB when the voice's amp fell (unfrozen: %s dB)" % (
            spectral.get("level_change_db"), spectral.get("control_change_db"))]
        if measured_pair(spectral.get("buzz")):
            told.append("its strongest amplitude modulation %s dB at %s Hz (the line %.0f dB unproven)" % (
                spectral["buzz"][0], spectral["buzz"][1], BUZZ_DB))
        if spectral.get("max_band_db") is not None:
            told.append("its bands within %s dB (smoothness unjudged)" % spectral["max_band_db"])
        pending.append("not yet: the spectral half: its rule cannot tell spectral from hold (the amp falls before "
                   "the ring, so a frozen hold keeps its level too), the mode was not read back, and the buzz "
                   "line has no proof that buzzes; told: " + "; ".join(told))
    else:
        mode, only = spectral.get("mode"), record(spectral["only_spectral"])
        trials = spectral.get("trials")
        scanned = [record(trial) for trial in trials if record(trial).get("scanned", True)] if isinstance(trials, list) else []
        windows = [trial.get("fft_window_db") for trial in scanned]
        windows.extend([spectral.get("hold_fft_db"), record(spectral.get("unscanned")).get("fft_window_db")])
        if len(scanned) < SPECTRAL_TRIALS or not all(audible_windows(levels) for levels in windows):
            pending.append("the three spectral sweeps, the hold control and the unscanned hold each need four audible 1 s windows")
        if not isinstance(mode, str) or not mode:
            pending.append("the spectral mode was unread")
        elif mode != "spectral":
            problems.append("the mode read back %s, not spectral" % mode)
        frozen, control = number(only.get("spectral_ratio")), number(only.get("hold_ratio"))
        if frozen is None or control is None:
            pending.append("the spectral or control pitch ratio was unread")
        else:
            parts.append("spectral freeze (mode read back: %s) on a sweep: its 1 s pitches within x%.3f (frozen in hold "
                         "mode: x%.2f)" % (mode, frozen, control))
        if frozen is not None and frozen > SPECTRAL_ONLY_RATIO:
            problems.append("the spectral freeze did not hold one spectrum")
        if control is not None and control < SPECTRAL_HOLD_MOVES:
            problems.append("the measure is blind: hold mode on the sweep did not move")
        if not click_count(spectral.get("clicks")):
            pending.append("the unscanned spectral click count was unread")
        elif spectral["clicks"]:
            problems.append("clicks in the spectral hold")
        if click_count(spectral.get("scan_clicks")):
            parts.append("%d clicks in the scanned holds (told, not judged: the unscanned hold is the player's)"
                         % spectral["scan_clicks"])
        line, proof = spectral.get("line"), spectral.get("line_proof")
        if measured_pair(spectral.get("buzz")):
            parts.append("its amplitude modulation's band maximum %.1f dB at %g Hz (told)" % tuple(spectral["buzz"]))
        if not measured_pair(line):
            pending.append("not yet: the spectral hold's buzz (no modulation line read)")
        else:
            parts.append("its strongest modulation line stands %.1f dB at %g Hz (the line %.0f dB)" % (
                line[0], line[1], BUZZ_LINE_DB))
            if line[0] >= BUZZ_LINE_DB:
                problems.append("the spectral hold buzzes")
        if not measured_pair(proof):
            pending.append("not yet: the buzz line (never shown failing on an injected buzz)")
        else:
            parts.append("an injected 10 %% buzz at %g Hz stands %.1f dB at %g Hz" % (BUZZ_PROOF_HZ, proof[0], proof[1]))
            if abs(proof[1] - BUZZ_PROOF_HZ) > BUZZ_STEP_HZ:
                problems.append("the measure is blind: the calibration peak missed the injected frequency")
            if proof[0] < BUZZ_LINE_DB:
                problems.append("the measure is blind: an injected buzz did not stand over the line")
    if unfiled(out.get("faults")):
        problems.append("unfiled console faults")
    what = "; ".join(parts + [faults_text(out.get("faults"), console_gaps(out))])
    if problems:
        return FAILED, "; ".join(problems) + ". " + "; ".join([what] + pending)
    if pending:
        return NOT_YET, "judged: " + "; ".join([what] + pending)
    return console_status(out, PASSED), what


HOLD_SECONDS = 55.0  # 16.1's "for a minute": the frozen span judged (from the stop to just before the release)
HOLD_LEVEL_DB = 1.0  # a frozen reverb's level trend over a minute (least squares): beyond it, it fades (or grows)
HOLD_TILT_DB = 1.5  # its tilt's trend over a minute (wavmeasure.TILT_*): beyond it, it brightens or dulls
HOLD_LEVEL_RANGE_DB = 1.0  # peak-to-peak level in the two-second windows of the held minute
HOLD_TILT_RANGE_DB = 4.0  # window tilt varies as the frozen modes beat
TAIL_RATIO = 1.5  # a released tail's seconds to -40 dB within this ratio of an unfrozen tail's at the same size
TAIL_STEP_DB = 10.0  # a quarter of the 40 dB decay lost in one 10 ms window is an abrupt step
TAIL_WATCH_S = 1.0  # observe the decay beyond -40 dB for at least a second
TAIL_REBOUND_DB = 3.0  # after reaching -40 dB, allow this much fluctuation above it
LIVE_BACK_S = 3.0  # released with sound playing, back to the live reverb within "about 3 s" (#6)
LIVE_CLOSE_DB = 6.0  # a window whose bands are within this of the live reverb's (wavmeasure.band_change_db) is it
SAME_DB = 1.0  # a frozen tail's level or tilt that moves less than this across a change has not changed
SAME_BAND_DB = 3.0  # nor a band (band_change_db, or 16.2's new sound's band) moving less than this
DAMP_MOVE_DB = 2.0  # damp at 0.9 and at 0.1 moves a frozen tail's tilt at least this each way from 0.5


def missing(out, keys):
    return [key for key in keys if out.get(key) in (None, {}, [])]


def judge_live(live, label, problems, short, shimmer, capture, side):
    """Require a command-timed take before interpreting the entry or the live windows."""
    import live_return
    import sections
    import wavmeasure
    for mode, reading in [("normal", live), *live_return.controls_of(live).items()]:
        if "clock_source" in reading and reading.get("stereo_clock") is not True:
            short.append("%s: %s stereo clock incomplete" % (label, mode))
        if reading.get("read_error"):
            short.append("%s: %s take unread (%s)" % (label, mode, reading["read_error"]))
    if "clock_source" in live and not live_return.bounds(live):
        short.append(label + ": device clock or server state unconfirmed for the new sound and release")
        return
    pair = live.get("clock_pair_s") or []
    closing = live.get("closing_pair_s") or []
    error = live.get("clock_error_s")
    b, release = live.get("b_s"), live.get("release_s")
    if (any(len(p) != 2 or abs(p[1] - p[0] - sections.PAIR_INTERVAL_S) > sections.PLACE_TOLERANCE_S
            for p in (pair, closing))
            or error is None or not 0 <= error <= wavmeasure.RISE_WINDOW_MS / 1000
            or b is None or release is None or not 0 <= pair[0] < pair[1] < b < release < closing[0]):
        short.append(label + ": no recorded clock for the new sound and release commands")
        return
    frozen, released = live.get("frozen_rise_db"), live.get("live_rise_db")
    if frozen is None or released is None:
        short.append(label + ": the new sound's band before or after release was not read")
    if frozen is not None and frozen > SAME_BAND_DB:
        problems.append(label + ": the new sound was heard in the frozen tail")
    if released is not None and released <= SAME_BAND_DB:
        problems.append(label + ": the new sound measure is blind: released, its band did not rise")
    scan = live_return.record(live.get("b_scan"))
    if any(scan.get(k) is None for k in ("frozen_peak_rise_db", "live_floor_rise_db", "back_s")):
        short.append(label + ": B's band was not read continuously across the closed and released intervals")
    if scan.get("frozen_peak_rise_db") is not None and scan["frozen_peak_rise_db"] > SAME_BAND_DB:
        problems.append("%s: a burst of the new sound was heard before release (%+.2f dB)" %
                        (label, scan["frozen_peak_rise_db"]))
    if scan.get("live_floor_rise_db") is not None and scan["live_floor_rise_db"] <= SAME_BAND_DB:
        problems.append(label + ": the new sound measure is blind: the live reference includes a weak B band")
    entered, window = live.get("entered_s"), live.get("entry_window_s")
    if entered is None or window is None:
        short.append(label + ": new sound's entry not found")
    elif entered + window < release - error:
        problems.append(label + ": the new sound entered before the release command")
    if live.get("frozen_distance_db") is None:
        short.append(label + ": the frozen-to-live distance was not read")
    elif live["frozen_distance_db"] <= LIVE_CLOSE_DB:
        problems.append(label + ": the live measure is blind: the frozen tail read as the live reverb")
    gap = live_return.record(scan.get("after_deadline_missing"))
    if (gap.get("start_s", 0) > release + error + LIVE_BACK_S and gap.get("end_s", 0) > gap["start_s"]
            and gap.get("rise_db") is not None and gap["rise_db"] <= SAME_BAND_DB):
        problems.append(label + ": B fell back to its pre-B level after the return deadline")
    if entered is not None and entered - release - error > LIVE_BACK_S:
        problems.append(label + ": B did not return within %g s of release" % LIVE_BACK_S)
    elif entered is not None and entered - release + error > LIVE_BACK_S:
        short.append(label + ": clock uncertainty crosses the B return deadline")
    live_return.judge_return(live, label, problems, short, shimmer, capture, side)


def judge_held_trial(trial, shimmer, problems, parts, short, capture, side):
    import live_return
    label = "shimmer %s" % shimmer
    hold, control, live = (trial.get(k) or {} for k in ("hold", "control", "live"))
    live = live_return.actual_take(live, capture, side)
    seconds = hold.get("seconds")
    if seconds is None or seconds < HOLD_SECONDS:
        short.append("%s: held minute unmeasured or shorter than %g s" % (label, HOLD_SECONDS))
    else:
        for feature, limit, fault in (("level", HOLD_LEVEL_DB, "fades (or grows)"),
                                      ("tilt", HOLD_TILT_DB, "brightens or dulls")):
            slope = hold.get(feature + "_per_min")
            if slope is None:
                short.append("%s: held %s trend unread" % (label, feature))
            else:
                parts.append("%s: %.0f s frozen, %s %+.2f dB per minute" % (label, seconds, feature, slope))
                if abs(slope) > limit:
                    problems.append("%s: the frozen tail %s" % (label, fault))
    for feature, limit in (("level", HOLD_LEVEL_RANGE_DB), ("tilt", HOLD_TILT_RANGE_DB)):
        span = hold.get(feature + "_range_db")
        if span is None:
            short.append("%s: the held %s range was not read" % (label, feature))
        else:
            parts.append("%s: frozen %s range %.2f dB" % (label, feature, span))
            if span > limit:
                problems.append("%s: frozen %s moved more than %g dB during the hold" % (label, feature, limit))

    slope = (control.get("hold") or {}).get("level_per_min")
    if slope is None:
        short.append(label + ": unfrozen hold sensitivity unread")
    else:
        parts.append("%s: unfrozen level trend %+.0f dB per minute" % (label, slope))
        if abs(slope) <= HOLD_LEVEL_DB:
            problems.append(label + ": the hold measure is blind: the unfrozen tail did not fade")
    live_clicks = live.get("clicks") if "clock_source" not in live or live_return.bounds(live) else None
    for take, count in (("frozen", trial.get("clicks")), ("live", live_clicks)):
        if count is None:
            short.append("%s: %s take's clicks were not read" % (label, take))
        elif count:
            problems.append("%s: %s take has %d click(s)" % (label, take, count))
        else:
            parts.append("%s: %s take has 0 clicks" % (label, take))

    cut, released, normal = trial.get("release_cut"), trial.get("release_tail_s"), control.get("tail_s")
    if cut is None:
        short.append(label + ": release cut unread")
    elif cut:
        problems.append(label + ": the release cut instead of a normal tail")
    if released is None or normal is None:
        short.append(label + ": released or unfrozen tail duration unread")
    else:
        parts.append("%s: released tail %.2f s to -40 dB (unfrozen %.2f s)" % (label, released, normal))
        if not normal or not normal / TAIL_RATIO <= released <= normal * TAIL_RATIO:
            problems.append(label + ": released with nothing playing, not a normal tail")
    if live:
        judge_live(live, label, problems, short, shimmer, capture, side)
        if live.get("back_s") is not None:
            parts.append("%s: nominal return to the live reverb %.2f s" % (label, live["back_s"]))
    else:
        short.append(label + ": live release unread")


def stereo_reverb(out, judge_channel):
    # Earlier summaries have left-channel spectra and tails; their click counts can include either output.
    historical = "right_channel" not in out
    label = "recorded" if historical else "left"
    status, detail = judge_channel(dict(out, fdn_side=0))
    right = out.get("right_channel")
    if not right:
        return (FAILED if status == FAILED else NOT_YET), label + ": " + detail + "; right: acoustic output unread"
    shared = {k: out[k] for k in ("stage_clocks", "held", "faults", "console_coverage", "small_reference_state", "matched_fdn", "fdn_capture", "live_captures", "acquisition_errors") if k in out}
    other_status, other_detail = judge_channel(dict(right, fdn_side=1, **shared))
    states = (status, other_status)
    overall = FAILED if FAILED in states else NOT_YET if NOT_YET in states else PASSED
    return overall, "left: " + detail + "; right: " + other_detail


def reverb_hold(out):
    return stereo_reverb(out, held_channel_verdict)


def held_channel_verdict(out):
    """16.1: the reverb (size 0.8, damp 0.5) frozen on a sound, the sound
    stopped: over the minute its level and tilt trend under HOLD_LEVEL_DB
    and HOLD_TILT_DB (an unfrozen tail, the proof, far beyond); no click in
    the take (the freeze, the hold, the release; a small injected pair
    found in a frozen tail, the proof); released with nothing playing its
    tail to -40 dB within TAIL_RATIO of an unfrozen tail's; released with
    a new sound playing, its bands within LIVE_CLOSE_DB of that sound's
    live reverb by LIVE_BACK_S (the frozen tail beyond it, the proof);
    each at shimmer 0 and 1."""
    import live_return
    shimmers = out.get("shimmers") or {}
    problems, parts, short = [], [], []
    proof = out.get("click_proof") or {}
    import sections
    clicks = proof.get("clicks")
    if clicks is None:
        short.append("the click proof lacks its observed times")
    elif not sections.pair_found(clicks):
        problems.append("the click measure is blind: the injected pair was not found")
    else:
        parts.append("a %g-scale click pair injected over a frozen tail found 1 s apart" % proof.get("amplitude", 0))
    for key in ("0", "1"):
        label = "shimmer " + key
        if shimmers.get(key):
            judge_held_trial(shimmers[key], int(key), problems, parts, short,
                             live_return.record(out.get("live_captures")).get(key), out.get("fdn_side", 0))
        else:
            short.append(label + ": trial unread")
    short.extend(out.get("acquisition_errors") or [])
    if unfiled(out.get("faults")):
        problems.append("unfiled console faults")
    what = "; ".join(parts) + "; " + faults_text(out.get("faults"), console_gaps(out))
    if problems:
        return FAILED, "; ".join(problems + short) + ". " + what
    if short:
        return NOT_YET, "not yet: " + "; ".join(short) + ". " + what
    return console_status(out, PASSED), what


def reverb_moves(out, large_reference=None):
    import section16
    if large_reference is None:
        from large_reference import placements
        large_reference = placements(None, out)
    unmarked = section16.unmarked_size_capture(out) and not any("size" in ref for ref in large_reference)
    right = out.get("right_channel")
    if not isinstance(right, dict) or not right:
        recovered = large_reference[1].get("size", {}) if len(large_reference) > 1 else {}
        if recovered.get("large_capture"):
            out = dict(out, right_channel={"size": recovered})
        elif right:
            out = dict(out, right_channel={})

    def verdict(channel):
        side = channel["fdn_side"]
        return moved_channel_verdict(channel, large_reference[side] if side < len(large_reference) else {}, unmarked)
    return stereo_reverb(out, verdict)


def moved_channel_verdict(out, reference, unmarked):
    """16.2, frozen: a size turned changes neither level nor tilt beyond
    SAME_DB (unfrozen, the same turn does: the proof) and takes effect at
    the release with no click (a shorter tail than at 0.8); FX's size row
    shows `held` frozen and not unfrozen; damp 0.9 and 0.1 move the tilt
    DAMP_MOVE_DB each way and back at 0.5 it is as before (SAME_DB);
    shimmer 1 moves no band beyond SAME_BAND_DB (unfrozen it does); a new
    sound's band rises less than SAME_BAND_DB (released, it rises)."""
    cached_size = out.get("size")
    if "size" in reference or cached_size is not None and not isinstance(cached_size, dict):
        size = dict(cached_size) if isinstance(cached_size, dict) else {}
        size.update(reference.get("size", {}))
        out = dict(out, size=size)
    problems, parts = [], []
    short = ["not measured: " + k for k in missing(out, ("size", "held", "damp", "shimmer", "new_sound"))]
    size, damp, shimmer = (out.get(k) or {} for k in ("size", "damp", "shimmer"))
    import section16
    def measured(figures, *keys):
        return isinstance(figures, dict) and all(section16.number(figures.get(k)) for k in keys)

    clocks = out.get("stage_clocks")
    if not isinstance(clocks, dict):
        clocks = {}
    placed = {}
    for kind in section16.STAGES:
        placed[kind], confirmed = section16.stage_windows(clocks.get(kind), kind)
        if not all(placed[kind]):
            short.append(kind + " stage windows unplaced")
        if not confirmed and any(placed[kind]):
            short.append(kind + " has an unconfirmed command")
    frozen, control = size.get("frozen_change"), size.get("control_change")
    if all(placed["size"]) and measured(frozen, "level_db", "tilt_db"):
        parts.append("size 0.8 to 0.3 frozen: level %+.2f dB, tilt %+.2f dB" % (frozen["level_db"], frozen["tilt_db"]))
    elif all(placed["size"]):
        short.append("frozen size unread")
    if all(placed["size_control"]) and measured(control, "level_db", "tilt_db"):
        parts.append("size unfrozen: level %+.2f dB, tilt %+.2f dB" % (control["level_db"], control["tilt_db"]))
    elif all(placed["size_control"]):
        short.append("unfrozen size unread")
    released, big, small = (size.get(k) for k in ("release_tail_s", "tail_at_size_s", "tail_at_small_s"))
    if size.get("release_cut") or released is not None and released <= 0:
        problems.append("the release after the size turn cut the tail")
    if reference.get("detail"):
        parts.append(reference["detail"])
    qualified = reference.get("placement") == "after stop"
    if not qualified:
        short.append("ordinary 0.8 stop timing unverified")
    if any(size.get(k) is None for k in ("release_tail_s", "release_cut", "tail_at_size_s", "reference_cut",
                                        "tail_at_small_s", "small_cut")):
        short.append("the released tail or its unfrozen size references were not read")
    if qualified and all(v is not None for v in (released, big, small)):
        parts.append("released tail %.2f s to -40 dB (unfrozen %.2f s from the acoustic fall at 0.8, %.2f s at 0.3)" % (
            released, big, small))
    if size.get("small_cut") or (qualified and
            (size.get("reference_cut") or small is not None and big is not None and not 0 < small < big)):
        problems.append("the size references did not show two normal tails, shorter at 0.3")
    release_placed, small_placed = section16.size_tail_placements(out)
    # Before marked ordinary stops (#1555), the judge used the two drops together.
    legacy_pair = unmarked and measured(size, "release_drop_db", "small_drop_db")
    for label, drop, placed_fall in (("released", size.get("release_drop_db"), release_placed),
                                     ("ordinary 0.3", size.get("small_drop_db"), small_placed)):
        if not section16.number(drop) or not (placed_fall or legacy_pair):
            short.append(label + " 10 ms tail drop unverified")
            continue
        parts.append("%s tail: largest 10 ms level drop %.2f dB" % (label, drop))
        if drop >= TAIL_STEP_DB:
            problems.append("the %s tail had an abrupt step during the decay" % label)
    if small is not None and released is not None and (
            not small / TAIL_RATIO <= released <= small * TAIL_RATIO or
            (qualified and big is not None and abs(released - small) >= abs(released - big))):
        problems.append("the size turned while frozen did not give a normal tail at the new size")
    for key in ("released_after", "small_after", "large_after"):
        after = size.get(key) or {}
        if after.get("peak_db") is not None and after["peak_db"] > -40 + TAIL_REBOUND_DB:
            problems.append("size tail %s rebounded to %.2f dB after reaching -40 dB" % (key, after["peak_db"]))
        if after.get("peak_db") is None or after.get("seconds", 0) < TAIL_WATCH_S:
            short.append("size tail %s was not observed for %g s after -40 dB" % (key, TAIL_WATCH_S))
    import tail_reference
    parts.extend(tail_reference.describe(size, release_placed and small_placed, -40 + TAIL_REBOUND_DB,
                                         TAIL_WATCH_S, large_placed=qualified))
    if size.get("clicks") is None:
        short.append("size release clicks unread")
    elif size["clicks"]:
        problems.append("a click at the release after the size turn")
    for state in ("frozen", "unfrozen"):
        row = (out.get("held") or {}).get(state + "_row") or []
        if "size" not in row:
            short.append("FX's %s size row was unread" % state)
        elif ("held" in row) != (state == "frozen"):
            problems.append("FX's size row lacks held while frozen" if state == "frozen" else
                            "the held check is blind: held shown unfrozen")
        else:
            parts.append("FX %s: %s" % (state, " ".join(row)))
    tilt, level = damp.get("tilt"), damp.get("level")
    base, dark, bright, back, shifted = placed["damp"]
    for key, window in (("0.9", dark), ("0.1", bright)):
        if base and window and measured(tilt, "0.5", key):
            parts.append("damp %s frozen: tilt %.2f dB (at 0.5, %.2f)" % (key, tilt[key], tilt["0.5"]))
        else:
            short.append("damp %s comparison unread" % key)
    for label, values in (("tilt", tilt), ("level", level)):
        if base and back and measured(values, "0.5", "back"):
            change = values["back"] - values["0.5"]
            parts.append("back at damp 0.5: %s %+.2f dB" % (label, change))
        else:
            short.append("return to damp 0.5: %s unread" % label)
    import reverb_twins
    reverb_twins.assess(out.get("matched_fdn"), out.get("fdn_capture"), out.get("fdn_side", 0),
                        placed, SAME_DB, DAMP_MOVE_DB, problems, parts, short)
    frozen, control = shimmer.get("frozen_change"), shimmer.get("control_change")
    if back and shifted and measured(frozen, "level_db", "band_db"):
        parts.append("shimmer 1 frozen: level %+.2f dB, bands %.2f dB" % (frozen["level_db"], frozen["band_db"]))
        if abs(frozen["level_db"]) > SAME_DB or frozen["band_db"] > SAME_BAND_DB:
            problems.append("shimmer added to the frozen tail")
    else:
        short.append("frozen shimmer unread")
    if all(placed["shimmer_control"]) and measured(control, "band_db"):
        parts.append("shimmer unfrozen: bands %.2f dB" % control["band_db"])
        if control["band_db"] <= SAME_BAND_DB:
            problems.append("the shimmer measure is blind: shimmer did not change the unfrozen reverb")
    elif all(placed["shimmer_control"]):
        short.append("unfrozen shimmer unread")
    live = (out.get("new_sound") or {}).get("take") or {}
    import live_return
    capture, side = live_return.record(out.get("live_captures")).get("new_sound"), out.get("fdn_side", 0)
    live = live_return.actual_take(live, capture, side)
    judge_live(live, "new sound", problems, short, 0, capture, side)
    if live.get("frozen_rise_db") is not None and live.get("live_rise_db") is not None:
        parts.append("a new sound's band frozen %+.2f dB (released: %+.2f dB)" %
                     (live["frozen_rise_db"], live["live_rise_db"]))
    short.extend(out.get("acquisition_errors") or [])
    if unfiled(out.get("faults")):
        problems.append("unfiled console faults")
    what = "; ".join(parts) + "; " + faults_text(out.get("faults"), console_gaps(out))
    if problems:
        return FAILED, "; ".join(problems + short) + ". " + what
    if short:
        return NOT_YET, "not yet: " + "; ".join(short) + ". " + what
    return console_status(out, PASSED), what


class ReverbObservations:
    """Collect known failures even when another observation is missing."""
    def __init__(self):
        self.failed, self.pending, self.told = [], [], []

    def check(self, label, values, predicate):
        if any(v is None for v in values):
            self.pending.append(label + " unread")
        elif not predicate(*values):
            self.failed.append(label + " failed (%s)" % ", ".join(map(str, values)))
        else:
            return True
        return False

    def state(self, label, reading, frozen, bypass):
        reading = reading or {}
        values = [reading.get(k) for k in ("lua", "engine", "bypass")]
        return self.check(label, values, lambda a, b, c: (a, b, c) == (frozen, frozen, bypass))

    def feedback(self, out):
        route = out.get("feedback") or {}
        if route.get("observed") is True:
            self.check("mapped MIDI output returned zero", [route.get("values")],
                       lambda values: bool(values) and values[-1] == 0)
            self.told.append("mapped port CC values %s" % route.get("values"))
        else:
            self.pending.append("no observed echo-enabled zero-based mapped port")

    def finish(self, out):
        self.check("script state restored", [out.get("restored")], lambda ok: ok is True)
        if out.get("error"):
            self.pending.append(out["error"])
        self.pending.extend(console_gaps(out))
        if out.get("faults") is None:
            self.pending.append("consoles unread")
        elif out["faults"]:
            self.failed.append(faults_text(out["faults"]))
        return (FAILED if self.failed else NOT_YET if self.pending else PASSED,
                "; ".join(self.failed + self.pending + self.told))


def toggle_drive_matches(reading, playing):
    import section16
    if not isinstance(reading, dict) or reading.get("running") != ("1000000" if playing else "0000000"):
        return False
    if not all(section16.matches(reading.get(k), 0) for k in ("source", "extra")):
        return False
    expected = {"voice": ["strataSaw", 1, section16.A_HZ] if playing else ["absent"],
                "stage": ["strataVoiceMix", 0, 0, 0, 1], "reverb": ["strataReverbFDN", 1]}
    if reading.get("delay") != ["absent"]:
        expected["delay"] = ["strataDelay", 0]
    for name, (synth, *controls) in expected.items():
        row = reading.get(name)
        if (not isinstance(row, list) or len(row) != 1 + len(controls) or row[0] != synth
                or not all(section16.matches(a, b) for a, b in zip(row[1:], controls))):
            return False
    return True


def toggle_action_bounds(capture, leg, case):
    """Bound the action in WAV seconds using recorder launch, process exit and actual frame count."""
    import section16
    if not isinstance(capture, dict) or not case or capture.get("case") != case:
        return None
    wav = {"released": "rt-toggles.wav", "reference": "rt-normal.wav", "large": "rm-tail.wav"}.get(leg)
    if (capture.get("wav") != wav or not capture.get("id") or type(capture.get("returncode")) is not int
            or capture["returncode"] != 0):
        return None
    for key, expected in (("before", dict(section16.TOGGLE_SETTINGS, playing=1)),
                          ("applied", {"frozen": 0, "stopped": 1}),
                          ("after", dict(section16.TOGGLE_SETTINGS, stopped=1))):
        values = capture.get(key)
        if not isinstance(values, dict) or not all(section16.matches(values.get(k), v) for k, v in expected.items()):
            return None
    rate, frames = capture.get("rate"), capture.get("frames")
    if type(rate) is not int or rate <= 0 or type(frames) is not int or frames <= 0:
        return None
    if frames != (12 if leg == "released" else 10) * rate or capture.get("error"):
        return None
    if not toggle_drive_matches(capture.get("drive_before"), True) or not toggle_drive_matches(capture.get("drive_after"), False):
        return None
    duration = frames / rate
    recording, action = capture.get("recorder_s"), capture.get("action_s")
    if not section16.ordered(recording) or not section16.ordered(action):
        return None
    start, end = recording
    if end - start < duration or not start <= action[0] <= action[1] <= end:
        return None
    # SSH startup and exit, and any time the recorder missed, widen these bounds.
    earliest, latest = action[0] - (end - duration), action[1] - start
    if 0 <= earliest <= latest <= duration:
        return earliest, latest


def toggle_decay_profiles(r, toggles, transitions_verified):
    import section16
    import tail_reference
    profiles = [[], []]
    limit = -40 + TAIL_REBOUND_DB
    for leg in ("released", "reference"):
        capture = toggles.get(leg + "_capture")
        if isinstance(capture, dict) and capture.get("error"):
            r.pending.append("%s recording: %s" % (leg, capture["error"]))
        bounds = toggle_action_bounds(capture, leg, toggles.get("console_token"))
        if bounds:
            r.told.append("%s applied action within WAV %.3f to %.3f s" % (leg, *bounds))
        else:
            r.told.append("%s recorder timing and engine endpoints unverified" % leg)
        marked = isinstance(capture, dict) and any(key in capture for key in ("timing_method", "frame_clock", "server_nodes"))
        other_leg = "released" if leg == "reference" else "reference"
        other = toggles.get(other_leg + "_capture")
        distinct = not isinstance(other, dict) or not isinstance(capture, dict) or capture.get("id") != other.get("id")
        events = None
        if marked and bounds and distinct and (leg == "reference" or transitions_verified):
            events = section16.toggle_frames.event_frames(capture, leg)
            # Both clocks observed this same command sequence. The frame
            # intervals already include one JACK period of ordering uncertainty.
            if events and any(hi / capture["rate"] < bounds[0] or lo / capture["rate"] > bounds[1]
                              for lo, hi in events.values()):
                events = None
        if marked:
            if events:
                for event, interval in events.items():
                    label = ("ninth stop" if event == "stop" else "tenth release") if leg == "released" else "ordinary stop"
                    r.told.append("%s at WAV frames %d–%d (%.5f–%.5f s)" %
                                  (label, *interval, interval[0]/capture["rate"], interval[1]/capture["rate"]))
            else:
                r.told.append("%s frame timing unverified" % leg)
        rows = toggles.get(leg + "_channels")
        if not isinstance(rows, list):
            continue
        for i, (side, row) in enumerate(zip(("left", "right"), rows)):
            if not isinstance(row, dict):
                continue
            profile = tail_reference.profile(row.get("after"), limit)
            fall = row.get("fall_s")
            if profile is None or not section16.number(fall):
                continue
            label = "%s %s" % (leg, side)
            if profile["crossing"] is None:
                r.told.append("%s: WAV fall %.3f s, no -40 dB crossing in %.3f s from %.2f dBFS, final %.2f dBFS" %
                              (label, fall, profile["duration"], profile["reference"], profile["final"]))
                continue
            crossing = fall + profile["crossing"]
            step, count = profile["step"], len(profile["levels"])
            active = profile["exceeding"]
            last = ", last at WAV %.3f s" % (crossing + active[-1] * step) if active else ""
            r.told.append("%s: WAV fall %.3f s (reference %.2f dBFS), -40 dB at %.3f s, envelope ends %.3f s; "
                          "peak %.2f dB relative (%.2f dBFS) at WAV %.3f s, %d windows in %d runs above %g dB, "
                          "longest %.3f s%s" % (label, fall, profile["reference"], crossing, fall + count * step,
                          profile["peak"] - profile["reference"], profile["peak"], crossing + profile["peak_time"],
                          len(active), profile["runs"], limit, profile["longest"], last))
            if not bounds or len(rows) != 2:
                continue
            rate, frames = capture["rate"], capture["frames"]
            window = max(1, int(rate * 10 / 1000))
            if (row.get("capture") == capture["id"] and type(row.get("channel")) is int and row["channel"] == i
                    and row.get("seconds") == frames / rate and frames / rate >= 9.5
                    and section16.number(row.get("early_db")) and row["early_db"] >= LATE_SILENT_DB
                    and step == window / rate and count == (frames - int(fall * rate)) // window
                    and round(profile["crossing"], 3) == row.get("tail_s")
                    and profile["windows"] * step >= TAIL_WATCH_S):
                if events:
                    placement = section16.toggle_frames.fall_placement(fall, rate, events)
                    r.told.append("%s fall %s" % (label, placement))
                    after_action = placement == ("after release" if leg == "released" else "after stop")
                else:
                    after_action = not marked and fall >= bounds[1]
                if after_action and transitions_verified:
                    profile["take"] = capture["id"]
                    profiles[i].append(profile)
    for side, pair in zip(("left", "right"), profiles):
        if len(pair) != 2 or pair[0]["step"] != pair[1]["step"] or pair[0]["take"] == pair[1]["take"]:
            r.told.append("%s toggle/ordinary decay comparison unverified" % side)
            continue
        released, ordinary = pair
        step = released["step"]
        common = min(len(p["levels"]) for p in pair)
        watch = min(p["windows"] for p in pair)
        excess = [sum(index < watch for index in p["exceeding"]) for p in pair]
        difference = tail_reference.relative_mean_square(released, common) - tail_reference.relative_mean_square(ordinary, common)
        r.told.append("matched %s: released minus ordinary %+d windows above %g dB over the common %.3f s "
                      "after each crossing, relative mean-square level %+.2f dB over the common %.3f s from each fall" %
                      (side, excess[0] - excess[1], limit, watch * step, difference, common * step))


def check_toggle_tails(r, toggles, transitions_verified):
    previous = len(r.pending) + len(r.failed)
    pair = {}
    for name in ("released", "reference"):
        channels = toggles.get(name + "_channels")
        if not isinstance(channels, list) or len(channels) != 2:
            r.pending.append("stereo %s tail unread" % name)
        pair[name] = channels if isinstance(channels, list) else []
        for n, trace in enumerate(pair[name][:2], 1):
            trace = trace or {}
            label = "%s channel %d" % (name, n)
            level = trace.get("early_db")
            if (trace.get("seconds") or 0) < 9.5 or level is None or level < LATE_SILENT_DB:
                r.pending.append(label + " needs a complete sounding take")
                continue
            r.check(label + " end level", [trace.get("end_db")], lambda db: db <= level - 40 + TAIL_REBOUND_DB)
            if trace.get("fall_s") is None or trace.get("tail_s") is None:
                r.pending.append(label + " decay to -40 dB unread")
            r.check(label + " cut", [trace.get("cut")], lambda cut: cut is False)
            after = trace.get("after") or {}
            r.check(label + " rebound", [after.get("peak_db")], lambda db: db <= -40 + TAIL_REBOUND_DB)
            if (after.get("seconds") or 0) < TAIL_WATCH_S:
                r.pending.append(label + " post-crossing watch too short")
    for n, (actual, control) in enumerate(zip(pair["released"], pair["reference"]), 1):
        r.check("matched channel %d decay" % n, [(actual or {}).get("tail_s"), (control or {}).get("tail_s")],
                lambda t,c: c > 0 and c / TAIL_RATIO <= t <= c * TAIL_RATIO)
    if len(r.pending) + len(r.failed) == previous:
        r.told.append("stereo decay verified")
    # A legacy left-channel record can still prove a cut or rebound.
    for name in ("cut", "control_cut"):
        if toggles.get(name) is True:
            r.failed.append(name + " on recorded channel")
    for name in ("after", "control_after"):
        peak = (toggles.get(name) or {}).get("peak_db")
        if peak is not None and peak > -40 + TAIL_REBOUND_DB:
            r.failed.append(name + " recorded tail rebounded")

    toggle_decay_profiles(r, toggles, transitions_verified)


def check_toggle_output(r, console):
    start, end, engine_end = (console.get(k) for k in ("start", "end", "engine_end"))
    count = console.get("unexpected_count")
    if (console.get("complete") is not True or count is None or start is None or end is None
            or engine_end is None or not start <= end <= engine_end):
        r.pending.append("marked maiden output incomplete")
    lines = console.get("unexpected") or []
    if count is not None and count > len(lines):
        r.pending.append("older or truncated capture omitted some timestamped output")
    for entry in lines:
        if not isinstance(entry, (list,tuple)) or len(entry) != 3:
            r.pending.append("console output lacks its source and timestamp")
            continue
        source, stamp, line = entry
        if source not in ("matron","sclang") or not isinstance(stamp,(int,float)):
            r.pending.append("console output lacks its source and timestamp")
            continue
        # Old captures may contain setup noise between the sclang listener
        # arming and matron starting the first toggle. A capture without the
        # engine acknowledgement can still prove chatter during Lua's work.
        until = engine_end if source == "sclang" and engine_end is not None else end
        if start is not None and until is not None and start <= stamp <= until:
            r.failed.append("unexpected %s output during toggles: %s" % (source,line))


def reverb_transitions(out):
    """16.3: a bypass and two ordinary PSET reads, followed by ten script toggles."""
    r = ReverbObservations()
    if out.get("tier") != "high":
        return NOT_YET, "16.3 needs the high-tier FDN"
    lift = out.get("lift") or {}
    for key, frozen, bypass in (("before", 1, 0), ("bypassed", 0, 1), ("after", 0, 0)):
        r.state("bypass " + key, lift.get(key), frozen, bypass)
    r.check("sounding hold then empty lifted return", [lift.get("held_db"), lift.get("lifted_db")],
            lambda before, after: before >= LATE_SILENT_DB > after)
    r.check("lifted reverb accepts new sound", [lift.get("recovered_db")], lambda db: db >= LATE_SILENT_DB)
    reads = out.get("psets") or []
    for b in (0, 1):
        read = next((item for item in reads if item.get("bypass") == b), {})
        r.state("before PSET %d" % b, read.get("before"), 1, 0)
        r.state("after PSET %d" % b, read.get("after"), 1-b, b)
        r.check("PSET %d audio" % b, [read.get("before_db"), read.get("after_db")],
                lambda before, after: before >= LATE_SILENT_DB and
                (after < LATE_SILENT_DB if b else after >= LATE_SILENT_DB and abs(after - before) <= SAME_DB))
    toggles = out.get("toggles") or {}
    previous = len(r.pending) + len(r.failed)
    for field, label in (("events", "param"), ("engine_events", "engine")):
        events = toggles.get(field)
        if events is None:
            r.pending.append("timed %s transitions unread" % label)
        elif (len(events) != 10 or any(not isinstance(e, (list, tuple)) or len(e) != 2
                                       or not isinstance(e[0], (int, float)) or e[1] != (i+1) % 2
                                       for i, e in enumerate(events))):
            r.failed.append("did not observe ten alternating %s readbacks" % label)
        elif any(b[0] <= a[0] for a,b in zip(events, events[1:])) or events[-1][0]-events[0][0] > 2:
            r.failed.append("%s toggles did not span ten changes within two seconds" % label)
        else:
            r.told.append("ten %s toggles in %.3f s" % (label, events[-1][0]-events[0][0]))
    r.state("last release", toggles.get("end"), 0, 0)
    transitions_verified = len(r.pending) + len(r.failed) == previous
    r.check("toggle clicks", [toggles.get("clicks")], lambda n: n == 0)
    check_toggle_tails(r, toggles, transitions_verified)
    check_toggle_output(r, toggles.get("console") or {})
    r.feedback(out)
    r.pending.append("physical controller toggles and mapped LED feedback unmeasured")
    return r.finish(out)


def reverb_cpu_window(case, index):
    """Qualify a CPU pair member using the device timestamps, independently of its xrun verdict."""
    import math
    def number(value):
        return type(value) in (int, float) and math.isfinite(value)

    samples = case.get("samples") or []
    local = case.get("sampling") == "matron-clock"
    label = "window %d" % index
    absent = "20 paired CPU samples absent in " + label
    if len(samples) != 20:
        return absent, None
    baseline = case.get("baseline") or {}
    rate = case.get("ticks_per_second")
    if local:
        edges = [case.get(k) for k in ("start_before", "started", "ending", "ended")]
        if (not all(number(t) for t in edges) or edges != sorted(edges)
                or not 19.5 <= edges[2]-edges[1] <= edges[3]-edges[0] < 20.5
                or case.get("error") or case.get("counter_changed") or case.get("competing_reads") != 0
                or any(type(case.get(k)) is not int or case[k] < 0
                       for k in ("window_xruns", "before_xruns", "competing_xruns"))
                or type(rate) is not int or rate <= 0):
            return "device-local CPU %s edges or xrun ownership unconfirmed" % label, None
        if (not all(number(baseline.get(k)) for k in ("uptime","read_end","ticks","start_ticks"))
                or not edges[1]-.5 < baseline["uptime"] <= baseline["read_end"] <= edges[0]
                or baseline.get("lua_freeze") != case["frozen"]):
            return "device-local CPU baseline unconfirmed in " + label, None
    pid = samples[0].get("scsynth_pid")
    if pid in (None, "none"):
        return absent, None
    previous = baseline
    for i, s in enumerate(samples, 1):
        if (not all(number(s.get(k)) for k in ("elapsed", "scsynth_cpu", "jack_cpu"))
                or s["jack_cpu"] < 0 or s["scsynth_cpu"] < 0):
            return absent, None
        if s.get("scsynth_pid") != pid:
            return "CPU process identity changed in " + label, None
        start = end = s["elapsed"]
        if local:
            if (not all(number(s.get(k)) for k in ("uptime", "read_end", "ticks", "start_ticks"))
                    or (pid,s["start_ticks"]) != (baseline.get("scsynth_pid"),baseline["start_ticks"])
                    or s.get("lua_freeze") != case["frozen"]):
                return "CPU freeze or process identity changed in " + label, None
            dt, ticks = s["uptime"]-previous["uptime"], s["ticks"]-previous["ticks"]
            if (dt <= 0 or ticks < 0 or previous["read_end"] > s["uptime"]
                    or not math.isclose(s["scsynth_cpu"], 100*ticks/(rate*dt), abs_tol=1e-7)):
                return "scsynth CPU lacks a matching /proc interval in " + label, None
            start, end = s["uptime"]-edges[1], s["read_end"]-edges[1]
            if not math.isclose(start, s["elapsed"], abs_tol=1e-7) or s["read_end"] > edges[2]:
                return "CPU reading outside its observed edges in " + label, None
            previous = s
        elif type(s.get("xruns")) is not int or s["xruns"] < 0:
            return absent, None
        if not i-.5 <= start <= end < i+.5:
            return "CPU sample timing outside tolerance: %s sample %d at %.2f–%.2f s" % (label,i,start,end), None
    return None, (pid, baseline.get("start_ticks"))


def reverb_cost(out):
    """16.4: paired physical CPU readings and the actual allocation graph."""
    from statistics import median
    r = ReverbObservations()
    if out.get("tier") != "high" or "Raspberry Pi 4" not in (out.get("board") or ""):
        return NOT_YET, "16.4 needs a Pi 4 on high"
    for fault in out.get("faults") or []:
        line = fault[2] if isinstance(fault,(list,tuple)) else str(fault)
        if "alloc failed" in line.lower() or ("/s_new" in line and "FAILURE" in line):
            r.failed.append("server allocation failure: " + line)
    windows = out.get("windows") or []
    import section16
    paired, process_ids, graphs, roots = [], set(), [], set()
    voices = {"strataKarplus": 7, "strataGrainRing": 7, "strataVoiceMix": 7, "strataReverbFDN": 1}
    # CPU_SETUP enables delay and FDN, with all seven synth paths and no extra notes or modulation routes.
    workload = dict(voices, strataDelay=1, strataFastOffsets=1, strataFilter=3, strataInput=1,
                    strataMaster=1, strataMod=7, strataOutRingWrite=7, strataRingWrite=8, strataTapPreMaster=1)
    previous_end = None
    for index, case in enumerate(windows):
        samples = case.get("samples") or []
        xruns = sum(sample["xruns"] for sample in samples if isinstance(sample.get("xruns"), int) and sample["xruns"] > 0)
        local_window = case.get("sampling") == "matron-clock"
        edge_xruns = case.get("window_xruns")
        if local_window and type(edge_xruns) is int and edge_xruns > 0:
            xruns = edge_xruns
        competing_xruns = case.get("competing_xruns")
        if local_window and type(competing_xruns) is int and competing_xruns > 0:
            xruns += competing_xruns
        if xruns:
            r.failed.append("%d xruns in CPU window %d" % (xruns,index+1))
        state = case.get("frozen")
        requested = state in (0, 1)
        if not requested:
            r.pending.append("CPU freeze state unread")
        label = "CPU window %d" % (index + 1)
        endpoints_ok = requested
        for when in ("before", "after"):
            reading = case.get(when) or {}
            if not requested and reading.get("lua") in (0, 1) and reading.get("engine") in (0, 1):
                if reading["lua"] != reading["engine"]:
                    r.failed.append("%s %s Lua and engine freeze readbacks disagree" % (label, when))
            for key, expected in (("lua", state), ("engine", state), ("bypass", 0)):
                if (requested or key == "bypass") and not r.check(
                        "%s %s %s" % (label, when, key), [reading.get(key)], lambda n: n == expected):
                    endpoints_ok = False
            if local_window:
                graph = case.get("graph_" + when) or {}
                tree = section16.scoped_tree(graph.get("root"),graph.get("reply"))
                if tree is not None:
                    roots.add(graph["root"])
            else:
                tree = case.get("tree_" + when)
            graphs.append(tree)
            if tree is None:
                endpoints_ok = False
                r.pending.append("seven-voice server tree unread")
            else:
                # Only the engine-root reply identifies all and only this workload's nodes.
                expected_tree = workload if local_window else voices
                names = sorted(tree.keys() | workload.keys()) if local_window else voices
                for name in names:
                    if not r.check("CPU graph " + name, [tree.get(name, 0)], lambda n: n == expected_tree.get(name, 0)):
                        endpoints_ok = False
        if not requested:
            continue
        if local_window:
            # A witnessed wrong state stands even when another CPU reading is absent.
            baseline = case.get("baseline") or {}
            if baseline.get("lua_freeze") is not None and baseline["lua_freeze"] != state:
                r.failed.append(label + " started with the wrong Lua freeze state")
            for second, sample in enumerate(samples, 1):
                actual = sample.get("lua_freeze")
                if actual is not None and actual != state:
                    r.failed.append("%s sample %d read Lua freeze %s, requested %s" % (label, second, actual, state))
                    break
        reason, identity = reverb_cpu_window(case, index+1)
        if reason:
            r.pending.append(reason)
            continue
        if local_window:
            if previous_end is not None and case["start_before"] <= previous_end:
                r.pending.append("CPU windows overlap or run out of order")
                continue
            previous_end = case["ended"]
        process_ids.add(identity)
        if not local_window:
            r.pending.append("legacy CPU window %d lacks device-clock and counter edges" % (index+1))
            continue
        if xruns or not endpoints_ok:
            continue
        paired.append((state, median(s["jack_cpu"] for s in samples), median(s["scsynth_cpu"] for s in samples)))
    if len({pid for pid, start in process_ids}) > 1 or len({start for pid, start in process_ids if start is not None}) > 1:
        r.failed.append("scsynth process changed between CPU windows")
    matched = len(graphs) == 12 and graphs[0] and len(roots) <= 1 and all(tree == graphs[0] for tree in graphs)
    if graphs and not matched:
        r.pending.append("CPU workload differed or was unread across windows")
    if len(paired) == len(windows) == 6 and matched and len(process_ids) == 1 and [p[0] for p in paired] == [0,1,1,0,0,1]:
        for field, name in ((1, "JACK"), (2, "scsynth")):
            ordinary = [p[field] for p in paired if p[0] == 0]
            changes = []
            for i in (0, 2, 4):
                off, on = sorted(paired[i:i+2])
                changes.append(on[field] - off[field])
            r.told.append("%s paired changes %s percentage points, median %+.2f, unfrozen spread %.2f" %
                          (name, [round(d, 2) for d in changes], median(changes), max(ordinary)-min(ordinary)))
        r.pending.append("CPU margin awaits device calibration")
    else:
        r.pending.append("three matched frozen/unfrozen pairs unmeasured")
    pool_controls = [
        r.check("configured RT pool (KB)", [out.get("rt_pool_kb")], lambda n: n == 8192),
        r.state("pool freeze", out.get("pool_state"), 1, 0),
        r.check("both shimmer loops enabled", [out.get("shimmers")], lambda x: x == [1, 1]),
        r.check("scatter on all voices and destinations", [out.get("scatter_channels")], lambda n: n == 35),
    ]
    for when in ("before", "after"):
        memory = out.get("memory_" + when + "_switch")
        if memory:
            r.told.append("RT memory %s source switch: %s free bytes, largest chunk %s" %
                          (when, memory.get("free_bytes"), memory.get("largest_chunk_bytes")))
    required = {"strataKarplus": 14, "strataGrainBuf": 7, "strataGrainRing": 14, "strataRingWriteSpectral": 7,
                "strataEnvelope": 16, "strataScatter": 1, "strataVoiceMix": 7, "strataReverbFDN": 1,
                "strataFastLfo": 6, "strataDelay": 1, "strataOutRingWrite": 7}
    trees = out.get("pool_trees") or []
    observed = out.get("pool_observation")
    if observed is not None:
        trees = []
        root = observed.get("root")
        raw = observed.get("running") or ""
        times = observed.get("switch_times") or []
        gap = round(times[1]-times[0], 6) if len(times)==2 and all(type(t) in (int,float) for t in times) else None
        if gap is None or not 0.19 <= gap <= 0.21:
            r.pending.append("200 ms source-switch interval unconfirmed (observed %s s)" % gap)
        if (gap is not None and 0.19 <= gap <= 0.21 and section16.pool_resumed(observed)
                and all(observed.get(k) is True for k in ("switch_confirmed", "pause_ack", "resume_ack"))
                and not observed.get("error") and (not roots or roots == {root})):
            counts = section16.scoped_tree(root,raw)
            if counts is not None:
                counts["strataFastLfo"] = sum(counts.get("strataFastLfo" + shape, 0) for shape in
                                               ("Sine","Tri","Square","Up","Down","Sah","Smooth","Drunk"))
                trees.append(counts)
        if not section16.pool_resumed(observed):
            r.pending.append("pool source groups' resumption unconfirmed")
    if not trees:
        r.pending.append("pool allocation graph unread")
    elif any(all(tree.get(k, 0) == n for k, n in required.items()) for tree in trees):
        if observed is None:
            r.pending.append("legacy pool counts lack the scoped raw server reply")
        elif all(pool_controls):
            r.told.append("simultaneous allocation graph observed in configured %s KB" % out.get("rt_pool_kb"))
    else:
        def present(tree):
            return sum(min(tree.get(k, 0), n) for k,n in required.items())
        best = max(trees, key=present)
        r.pending.append("pool overlap incomplete: " + ", ".join("%s %d/%d" % (k,best.get(k,0),n)
                         for k,n in required.items() if best.get(k,0) != n))
    return r.finish(out)


def reverb_standard(out):
    """16.5: refuse a freeze with the standard reverb in use."""
    r = ReverbObservations()
    if out.get("tier") != "standard":
        return NOT_YET, "standard tier required"
    board = out.get("board") or ""
    if "Compute Module 3" not in board:
        r.pending.append("board %s is only a proxy for the CM3" % (board or "unread"))
    for name in ("before", "param", "after_alt"):
        r.state("standard " + name, out.get(name), 0, 0)
    if out.get("selected") != ["reverb", "freeze"] or "freeze" not in (out.get("row") or []):
        r.pending.append("selected FX reverb freeze row unread")
    else:
        r.check("unavailable FX freeze row", [out["row"]], lambda row: "--" in row)
        r.told.append("FX row: " + " ".join(out["row"]))
    levels = out.get("return_ac_db") or {}
    # Old records included DC. Total RMS below the floor still proves
    # silence, although a high total cannot prove an audible return.
    legacy = out.get("return_db") or {}
    for name in ("before", "param", "alt"):
        if name not in levels:
            for n, total in enumerate(legacy.get(name) or [], 1):
                if total is not None and total < LATE_SILENT_DB:
                    r.failed.append("legacy total RMS %s channel %d already below the audible floor" % (name,n))
    for name in ("off", "before", "param", "alt"):
        pair = levels.get(name)
        if not isinstance(pair, list) or len(pair) != 2:
            r.pending.append("stereo standard return %s unread" % name)
            continue
        for n, level in enumerate(pair):
            if name == "off":
                r.check("muted return channel %d" % (n+1), [level], lambda db: db < LATE_SILENT_DB)
            else:
                r.check("sounding return %s channel %d" % (name,n+1), [level], lambda db: db >= LATE_SILENT_DB)
                before = levels.get("before") or []
                if name != "before" and len(before) == 2:
                    r.check("matched return %s channel %d" % (name,n+1), [level,before[n]],
                            lambda db,ref: abs(db-ref) <= SAME_DB)
    r.feedback(out)
    r.pending.append("mapped controller request/returned zero and matched 3.8 sound comparison unmeasured")
    verdict, what = r.finish(out)
    if verdict == FAILED and "Compute Module 3" not in board:
        what = "%s: %s" % (UNDER_PROXY, what)
    return verdict, what


LOOP_INSIDE, LOOP_ONSETS = 0.95, 20  # the share of grains that must begin on the region's tone, of at least this many


def loop_count(value):
    return type(value) is int and value >= 0 and late_number(value)


def loop_grains(row):
    """Read a quarter or count pair, checking any redundant frequency or fraction evidence."""
    if not isinstance(row, dict) or not loop_count(row.get("onsets")):
        return None
    count = row["onsets"]
    inside, outside = row.get("inside"), row.get("outside")
    if "inside" in row and (not late_number(inside) or not 0 <= inside <= 1):
        return None
    if "outside" in row and (not loop_count(outside) or outside > count):
        return None
    if "tones" in row:
        tones = row["tones"]
        if (not isinstance(tones, dict) or not tones.keys() <= {"300", "600", "1200", "2400", "other"}
                or not all(loop_count(n) for n in tones.values())):
            return None
        tagged = sum(tones.values())
        if tagged > count:
            return None
        if tagged < count and ("600" not in tones or (inside is None and outside is None)):
            return None  # a partial histogram alone does not identify the missing bins
        escaped = count - tones.get("600", 0)
        if outside is not None and outside != escaped:
            return None
        outside = escaped
    if outside is not None:
        fraction = (count - outside) / max(1, count)
        if inside is not None and inside not in (fraction, round(fraction, 2), round(fraction, 3)):
            return None  # saved summaries include both two- and three-place shares
        inside = fraction  # the measured bins resolve a threshold hidden by summary rounding
    return count, inside, outside


def loop_outside(row):
    measured = loop_grains(row)
    if measured is not None and measured[2] is not None:
        return measured[0], measured[2]
    return None


def loop_escape_counts(escape):
    if not isinstance(escape, dict):
        return None
    if "takes" not in escape and "expected_takes" not in escape:
        return loop_outside(escape)
    takes = escape.get("takes")
    if not isinstance(takes, list) or not takes:
        return None
    expected = escape.get("expected_takes", len(takes))  # old completed series have no declared length
    if not loop_count(expected) or len(takes) != expected:
        return None
    count = outside = 0
    for take in takes:
        measured = loop_outside(take)
        if measured is None:
            return None
        count += measured[0]
        outside += measured[1]
    return count, outside


@with_restore_status
def loop_region(out):
    """4.2: a buffer of four tones (a quarter each), the loop on the
    second: short separate grains (spread 1) begin on the region's tone,
    forward and reversed (a reversed grain begins where it starts, reading
    back); the proof, a region reaching into the third quarter, has grains
    beginning on that tone. Long grains play on past the region's end (a
    reversed one past its start), as designed (docs/design/3.2-design.md:
    "A grain starts inside the loop. It may play past the loop's end"):
    told, not judged."""
    if not isinstance(out, dict):
        return NOT_YET, "loop-region measurements unread"
    problems, parts, pending = [], [], []
    for name in ("forward", "reverse", "proof"):
        measured = loop_grains(out.get(name))
        if measured is None or measured[0] < LOOP_ONSETS or measured[1] is None:
            pending.append("%s quarter: need %d separate grains and their inside fraction" % (name, LOOP_ONSETS))
            continue
        onsets, inside, _ = measured
        if name == "proof":
            parts.append("a region reaching into the next quarter: %d %% on the region's tone" % round(inside * 100))
            if inside >= LOOP_INSIDE:
                problems.append("the measure is blind: grains of a region past the quarter all read as inside")
        else:
            parts.append("%s: %d %% of %d grains began on the region's tone" % (name, round(inside * 100), onsets))
            if inside < LOOP_INSIDE:
                problems.append("%s grains began outside the region" % name)

    spill = out.get("spill")
    if isinstance(spill, dict):
        for name in ("forward", "reverse"):
            levels = spill.get(name)
            if isinstance(levels, dict):
                bands = sorted((hz, db) for hz, db in levels.items() if isinstance(hz, str) and late_number(db))
                if bands:
                    parts.append("0.5 s grains play on past the region's end as designed (%s: %s)" %
                                 (name, ", ".join("%s Hz %.1f dB" % pair for pair in bands)))

    if out.get("short") is None or out.get("escape") is None:
        pending.append("not calibrated: need a short region and a few-percent escape proof")
    short = out.get("short")
    short = short if isinstance(short, dict) else {}
    outside = 0
    for name in ("forward", "reverse"):
        observed = loop_outside(short.get(name))
        if observed is None or observed[0] < SHORT_MIN_ONSETS:
            pending.append("short %s: need %d measured grains" % (name, SHORT_MIN_ONSETS))
        if observed is not None:
            onsets, escaped = observed
            outside += escaped
            parts.append("short %s: %d of %d grains began outside" % (name, escaped, onsets))
    if "forward" not in short and "reverse" not in short:
        # Aggregate-only archives can establish an escape, but cannot prove both directions clean.
        historical = loop_outside(short)
        if historical is not None:
            outside = historical[1]
    if outside > SHORT_OUTSIDE:
        problems.append("grains of the short region began outside it")

    escape = out.get("escape")
    measured = loop_escape_counts(escape)
    over = escape.get("over", 0.04) if isinstance(escape, dict) else None
    if measured is None or measured[0] < SHORT_MIN_ONSETS or not late_number(over) or not 0 < over < 1:
        pending.append("the complete escape proof needs %d measured grains" % SHORT_MIN_ONSETS)
    else:
        onsets, outside = measured
        parts.append("a region %d %% too long: %d of %d grains began outside" % (round(100 * over), outside, onsets))
        if outside <= SHORT_OUTSIDE:
            problems.append("the measure is blind: a region a few percent too long read as inside")
    what = "; ".join(parts)
    if problems:
        return FAILED, "; ".join(problems) + ". " + "; ".join(parts + pending)
    if pending:
        return NOT_YET, "; ".join(pending + parts)
    return PASSED, what


SHORT_OUTSIDE = 1  # at most one of 50 or more grains of the short region may start outside it
SHORT_MIN_ONSETS = 50  # each short direction and the escape proof judged on at least this many grains


RISING_FORWARD, RISING_REVERSED = 0.6, 0.4  # rising_fraction of upward chirps forward, reversed (on its side)
JITTER_HEARD_ST, JITTER_NONE_ST = 2.0, 0.5  # pitch_spread with the jitter at 12 st, and at 0
IN_KEY, OFF_KEY = 0.9, 0.75  # in_scale_fraction quantized, and (the proof) not
MIN_QUANTIZE_GRAINS, MIN_QUANTIZE_TAKES = 30, 3  # quantize judged per grain on at least this many, over these takes


@with_restore_status
def variation(out):
    """4.3: reverse 0 % reads upward chirps rising, 100 % falling; pitch
    jitter 12 st spreads the grains' pitch, 0 does not; with the jitter,
    scale quantize (C major) keeps the grains in key, while off it does not."""
    if not isinstance(out, dict):
        return NOT_YET, "variation measurements unread"
    parts, problems, pending = [], [], []

    def reading(group, key, label, *, minimum=None, maximum=None, failure=None):
        fields = out.get(group)
        value = fields.get(key) if isinstance(fields, dict) else None
        if not late_number(value) or value < 0 or (group != "spread" and value > 1):
            pending.append(label + " unread")
            return
        parts.append("%s: %.2f" % (label, value))
        if (minimum is not None and value < minimum) or (maximum is not None and value > maximum):
            problems.append(failure)

    reading("rising", "0", "chirps rising at reverse 0 %", minimum=RISING_FORWARD,
            failure="reverse probability not heard as set")
    reading("rising", "100", "chirps rising at reverse 100 %", maximum=RISING_REVERSED,
            failure="reverse probability not heard as set")
    reading("spread", "0", "pitch spread at jitter 0 (st)", maximum=JITTER_NONE_ST,
            failure="pitch jitter not heard as set")
    reading("spread", "12", "pitch spread at jitter 12 (st)", minimum=JITTER_HEARD_ST,
            failure="pitch jitter not heard as set")
    # The older per-frame test still witnesses failures on captures predating per-grain measurement.
    per_frame = "quantize" not in out
    reading("in_scale", "on", "frames in C major with quantize on", minimum=IN_KEY if per_frame else None,
            failure="quantized grains out of key")
    reading("in_scale", "off", "frames in C major with quantize off", maximum=OFF_KEY if per_frame else None,
            failure="the measure is blind: unquantized jittered grains read in key")
    reading("references", "straight_file", "sox's upward chirps", minimum=RISING_FORWARD,
            failure="the measure is blind: sox's upward chirps did not read rising")
    for key, label in (("reversed_file", "sox's reversed chirps"),
                       ("reversed_through", "the reversed file through Strata at reverse 0")):
        reading("references", key, label, maximum=RISING_REVERSED,
                failure="the measure is blind: sox's reversed chirps did not read falling")

    readings = []
    quantize = out.get("quantize")
    for name in ("on", "off"):
        setting = quantize.get(name) if isinstance(quantize, dict) else None
        if not isinstance(setting, dict):
            pending.append("quantize %s per-grain observations unread" % name)
            continue
        by_take = setting.get("by_take")
        # Legacy totals can show wrong pitches but cannot establish repetition.
        rows = [setting] if by_take is None else by_take
        if not isinstance(rows, list):
            rows = []
        valid = [row for row in rows if isinstance(row, dict)
                 and type(row.get("grains")) is int and type(row.get("in_key")) is int
                 and 0 <= row["in_key"] <= row["grains"]]
        count = sum(row["grains"] for row in valid)
        in_key = sum(row["in_key"] for row in valid)
        counts = [row["grains"] for row in valid]
        productive = sum(n > 0 for n in counts)
        if (by_take is None or len(valid) != len(rows) or productive < MIN_QUANTIZE_TAKES
                or count < MIN_QUANTIZE_GRAINS):
            pending.append("quantize %s needs %d grains over %d productive takes (counts by take: %s)" % (
                name, MIN_QUANTIZE_GRAINS, MIN_QUANTIZE_TAKES, counts if by_take is not None else "unrecorded"))
        readings.append("%s: %d of %d (%s)" % (name, in_key, count,
                        "%d takes" % productive if by_take is not None else "takes unverified"))
        if count >= MIN_QUANTIZE_GRAINS:
            if name == "on" and in_key / count < IN_KEY:
                problems.append("quantized grains out of key")
            if name == "off" and in_key / count > OFF_KEY:
                problems.append("the measure is blind: unquantized jittered grains read in key")
    if readings:
        parts.append("grains in C major with quantize " + ", ".join(readings))
    what = "; ".join(parts)
    if problems:
        return FAILED, "; ".join(dict.fromkeys(problems)) + ". " + what
    if pending:
        return NOT_YET, "not calibrated: %s. Figures: %s" % ("; ".join(pending), what)
    return PASSED, what


FILTER_SLOPE_DB, BAND_PEAK_DB, FLAT_DB = 20.0, 10.0, 6.0  # per-Hz band levels of white noise through each type
FDN_CAPTURE_MAX_DB = -10.0  # below the master output at its limiter ceiling (0.7 * 0.5 * tanh(2 * 0.95))
FDN_TRIALS = 3  # independent noise bursts sent through the FDN
FDN_TAIL_S = 1.7  # the full segment following the burst used for the ringing measure
RINGING_DB = 15.0  # a tail's narrowest peak over its neighborhood: above it, metallic
BYPASS_EFFECTS = ("delay", "reverb")  # each return measured alone (dry 0) before, during and after its bypass
BYPASS_BACK_DB = 6.0  # a lifted bypass brings its return back within this of its level before


def finite_fdn_reading(value):
    # JSON integers can exceed the range of the recorder's floating-point readings.
    return type(value) in (int, float) and abs(value) <= sys.float_info.max


def measurable_tail(tail):
    if not tail or not all(finite_fdn_reading(tail.get(key)) for key in ("seconds", "rms_db", "ringing_db")):
        return False
    if "capture_peak_db" in tail:  # earlier takes retained only the tail levels
        peak = tail["capture_peak_db"]
        if not finite_fdn_reading(peak) or peak > FDN_CAPTURE_MAX_DB:
            return False
    levels = tail.get("frame_db") or []
    return (tail["seconds"] >= FDN_TAIL_S and tail["rms_db"] >= wavmeasure.MEASURABLE_DB
            and all(finite_fdn_reading(level) for level in levels) and wavmeasure.tail_frames_audible(levels))


def fdn_channel(record, channel):
    """Early recordings retained the left channel alone."""
    if not isinstance(record, dict):
        return None
    if "channels" not in record:
        return record if channel == 0 else None
    channels = record.get("channels") or []
    start = record.get("start_s")
    if finite_fdn_reading(start) and start >= 0 and channel < len(channels):
        return channels[channel]


def fdn_score_text(db):
    if db != RINGING_DB and round(db, 1) == RINGING_DB:
        return "%s%g" % ("<" if db < RINGING_DB else ">", RINGING_DB)
    return "%.1f" % db


def filter_sends(out):
    """4.4: white noise through each filter type (per-Hz levels below,
    around and above the cutoff; off flat, the proof); each voice tried's
    delay and reverb send sounding with its dry at 0, and silent with the
    send at 0; no click at bypass toggles beyond the untoggled control; on
    high, the FDN's tail free of narrow peaks (the proof: a resonant burst
    into the send bus leaves one)."""
    problems, parts, pending = [], [], []
    filters = out.get("filters") or {}
    for name, upper, lower, minimum in (("lowpass", "low", "high", FILTER_SLOPE_DB),
                                        ("highpass", "high", "low", FILTER_SLOPE_DB),
                                        ("bandpass", "mid", None, BAND_PEAK_DB)):
        bands = filters.get(name) or {}
        sides = (lower,) if lower else ("low", "high")
        if any(bands.get(key) is None for key in (upper, *sides)):
            pending.append("the filters (%s not measured)" % name)
            continue
        delta = bands[upper] - max(bands[side] for side in sides)
        parts.append("%s %s %.1f dB" % (name, upper + "-" + lower if lower else "over its sides", delta))
        if delta < minimum:
            problems.append("the %s %s" % (name, "does not cut" if lower else "does not pass a band"))
    off = filters.get("off") or {}
    if all(off.get(k) is not None for k in ("low", "mid", "high")):
        spread = max(off.values()) - min(off.values())
        parts.append("off within %.1f dB" % spread)
        if spread > FLAT_DB:
            problems.append("the measure is blind: unfiltered noise did not read flat")
    else:
        pending.append("the unfiltered noise (not measured)")
    voices = out.get("sends") or {}
    if not voices:
        pending.append("the sends (no send tried)")
    elif not {"1", "7"}.issubset(voices):
        pending.append("the sends need both voices 1 and 7")
    for voice, sends in sorted(voices.items()):
        for name in ("delay", "reverb"):
            on, off = sends.get(name), sends.get(name + "_off")
            if on is None or off is None:
                pending.append("voice %s's %s send needs both levels" % (voice, name))
            if on is not None and on < LATE_SILENT_DB:
                problems.append("voice %s's %s send is silent at %.1f dB" % (voice, name, on))
            if off is not None and off >= LATE_SILENT_DB:
                problems.append("voice %s's %s send still sounds (%.1f dB at 0)" % (voice, name, off))
        if all(k in sends for k in ("delay", "delay_off", "reverb", "reverb_off")):
            parts.append("voice %s: delay %.1f dB, reverb %.1f dB (%.1f and %.1f dB at 0)" % (
                voice, sends["delay"], sends["reverb"], sends["delay_off"], sends["reverb_off"]))
    judged = list(parts)
    fdn = out.get("fdn") or {}
    ringing_proof = fdn.get("proof_kind") == "rings"
    if fdn.get("tier") == "high" and not ringing_proof:
        pending.append("the FDN's tail (a ringing proof is missing or was a steady tone: the %.0f dB line has "
                       "never read a ringing tail)" % RINGING_DB)
        if finite_fdn_reading(fdn.get("ringing_db")):
            parts.append("the FDN's tail: narrowest peak %.1f dB over its neighborhood" % fdn["ringing_db"])
    bypass = out.get("bypass") or {}
    clicks, control = bypass.get("clicks"), bypass.get("control_clicks")
    if clicks is not None and control is not None:
        parts.append("%s bypass toggles: %d clicks (untoggled: %d)" % (bypass.get("toggles"), clicks, control))
        if clicks > control:
            problems.append("a bypass toggle clicks")
    if clicks is None or control is None or bypass.get("toggles") != 4:
        pending.append("the bypass toggles (not measured)")
    returns = bypass.get("returns") or {}
    for name in BYPASS_EFFECTS:
        levels = returns.get(name) or {}
        before, muted, after = (levels.get(k) for k in ("before", "bypassed", "after"))
        if None in (before, muted, after):
            pending.append("the bypass toggles (%s return never shown to act)" % name)
        else:
            parts.append("%s's return %.1f dB, bypassed %.1f dB, lifted %.1f dB" % (name, before, muted, after))
        if ((muted is not None and muted >= LATE_SILENT_DB) or (before is not None and before < LATE_SILENT_DB)
                or (after is not None and before is not None and abs(after - before) > BYPASS_BACK_DB)):
            problems.append("the bypass toggles did not silence and bring back the %s return" % name)
    if fdn.get("tier") == "high":
        tails = fdn.get("tails") or []
        proof = fdn.get("proof_tail") if ringing_proof else None
        for channel, side in enumerate(("left", "right")):
            readings = [fdn_channel(tail, channel) for tail in tails]
            observed = [(reading["ringing_db"], reading.get("ringing_db_unrounded") is True)
                        for reading in readings if measurable_tail(reading)]
            control = fdn_channel(proof, channel)
            if len(observed) < FDN_TRIALS or len(observed) != len(tails):
                pending.append("the %s FDN return needs three full audible %.1f s tails with recording headroom" % (side, FDN_TAIL_S))
            calibration, proof_unrounded = None, False
            if measurable_tail(control):
                calibration = control["ringing_db"]
                proof_unrounded = control.get("ringing_db_unrounded") is True
            else:
                pending.append("the %s FDN return needs an audible ringing proof with recording headroom" % side)
                if channel == 0 and ringing_proof:
                    calibration = fdn.get("proof_ringing_db")
            # Older summaries can still witness a failed left tail or a blind proof.
            summary = fdn.get("ringing_db") if channel == 0 and ringing_proof else None
            # At equal scores an unrounded crossing is conclusive.
            worst, unrounded = max(observed, default=(summary, False))
            if finite_fdn_reading(worst):
                parts.append("the %s FDN tail: narrowest peak %s dB over its neighborhood" % (side, fdn_score_text(worst)))
                if worst == RINGING_DB and not unrounded:
                    pending.append("the %s FDN tail was rounded to %g dB" % (side, RINGING_DB))
                elif worst >= RINGING_DB:
                    problems.append("the %s FDN tail rings" % side)
            if finite_fdn_reading(calibration):
                parts.append("its %s ringing proof: %s dB" % (side, fdn_score_text(calibration)))
                if calibration == RINGING_DB and not proof_unrounded:
                    pending.append("the %s FDN ringing proof was rounded to %g dB" % (side, RINGING_DB))
                elif calibration < RINGING_DB:
                    problems.append("the measure is blind: the %s proof did not read as ringing" % side)
    elif fdn.get("tier") == "standard":
        parts.append("no FDN on standard")
    elif fdn.get("tier") != "high":
        pending.append("the FDN run or the standard tier needs to be observed")
    errors = out.get("acquisition_errors") or []
    pending.extend(errors)
    what = "; ".join(parts + errors)
    if problems:
        return FAILED, "; ".join(problems) + ". " + what
    if pending:
        return NOT_YET, "judged: %s; not yet: %s; told: %s" % ("; ".join(judged), "; ".join(pending),
                                                                "; ".join(parts[len(judged):]))
    return PASSED, what


# #1391: the engine gate on the device. The events its gate-on run must
# hold (section1391.gated), each by its label
GATE_SWITCH_EVENTS = ("fast source switches", "all seven at once")
GATE_EVENTS = ("set load (cuts)", "set load (tide)", *GATE_SWITCH_EVENTS)


# Run-time readbacks for the confirmed bucket (ENGINE_GATE) and the
# positive controls. The controls open both capacity and refill.
GATE_WINDOW, GATE_REFILL, OPEN_GATE_WINDOW = 100, 40, 100000
GATE_SETTINGS = {"window": GATE_WINDOW, "refill": GATE_REFILL, "checks": True}
OPEN_GATE_SETTINGS = {"window": OPEN_GATE_WINDOW, "refill": OPEN_GATE_WINDOW, "checks": False}
UNPACED_SETTINGS = dict(OPEN_GATE_SETTINGS, checks=True)


def settings_problems(label, settings, wanted):
    """Why a run's recorded gate settings are not those it was to run at
    (none recorded included): [] when they are."""
    if not settings:
        return ["%s's gate settings not recorded" % label]
    missing = [key for key in wanted if settings.get(key) is None]
    if missing:
        return ["%s's gate settings missing %s" % (label, ", ".join(missing))]
    if any(settings[key] != value for key, value in wanted.items()):
        return ["%s ran at the gate's settings %s, expected %s" % (label, settings, wanted)]
    return []


def counts_lost(counts):
    """Lua's sent less sclang's received, or None when either is unread."""
    if not consistent_counts(counts):
        return None
    return counts["lua_sent"] - counts["sclang_received"]


def count_proof(proof):
    """The in-band counts proven under the gate (section1391.count_proof):
    a paced burst of one command counted exactly by name on both sides,
    and an unpaced burst with the checks off that loses commands, the
    rig's loss equal to the gate's counts less the engine's own and no
    more than the datagrams the socket dropped. Returns (proved, text)."""
    if not proof or not proof.get("paced") or not proof.get("unpaced"):
        return False, "no count proof"
    problems = []
    paced, unpaced = proof["paced"], proof["unpaced"]
    for name, burst, wanted in (("paced", paced, GATE_SETTINGS), ("unpaced", unpaced, OPEN_GATE_SETTINGS)):
        problems += settings_problems("the %s burst" % name, burst.get("settings"), wanted)
    if (any(burst.get(field) is None for burst in (paced, unpaced) for field in ("command", "n", "counts"))
            or any(unpaced.get(field) is None for field in ("gate_lost", "df20_rise"))):
        return False, "; ".join(problems + ["the count proof has unread burst measurements"])
    if not all(consistent_counts(burst["counts"]) for burst in (paced, unpaced)):
        return False, "; ".join(problems + ["the burst totals and named command counts are inconsistent"])
    counts, name = paced["counts"], paced["command"]
    sent = (counts.get("lua_names") or {}).get(name)
    heard = (counts.get("sclang_names") or {}).get(name)
    if not (sent == heard == paced["n"]) or counts_lost(counts) != 0:
        problems.append("a paced burst of %d %s counted %s sent, %s received (%s and %s in all)" % (
            paced["n"], name, sent, heard, counts.get("lua_sent"), counts.get("sclang_received")))
    lost = counts_lost(unpaced["counts"])
    if lost is None or lost <= 0:
        problems.append("the unpaced burst lost %s: the counts were not shown seeing a loss" % lost)
    elif lost != unpaced["gate_lost"] or unpaced["df20_rise"] < lost:
        problems.append("the unpaced burst's loss %d against the gate's counts less the engine's %s and the "
                        "socket's drops %s" % (lost, unpaced["gate_lost"], unpaced["df20_rise"]))
    text = ("a paced burst of %d %s counted %s on both sides; an unpaced burst of %d with the checks off lost %s by "
            "the in-band counts, %s by the gate's counts less the engine's, %s datagrams dropped at sclang's socket"
            % (paced["n"], name, heard, unpaced["n"], lost, unpaced["gate_lost"], unpaced["df20_rise"]))
    if not problems:
        text += ("; its %d commands counted exactly rule out a miscount at more than %.1f %% of commands at %.0f %% "
                 "(one burst)" % (paced["n"], ruled_out_rate(paced["n"]) * 100, RULE_OUT_CONFIDENCE * 100))
    return not problems, ("; ".join(problems) + ". " + text) if problems else text


GATE_VOICES = 7
GATE_SETTLED_READS = 3
GATE_FIELDS = ("source", "type", "running", "voice_synth")


def gate_voice_readings(reads, count, require_synths=False):
    """Intersect observed differences across every prescribed pair. A well-formed
    prefix can establish its own mismatch, but cannot qualify the absent voices.
    Switch endpoints also require both sides to show a running synth source."""
    complete = isinstance(reads, (list, tuple)) and len(reads) == count
    differences = None
    for pair in reads if isinstance(reads, (list, tuple)) else ():
        hits = {}
        if not isinstance(pair, (list, tuple)) or len(pair) != 2:
            pair = (None, None)
        lua, engine = (side if isinstance(side, (list, tuple)) else [] for side in pair)
        complete = complete and len(lua) == len(engine) == GATE_VOICES
        for v, (mine, theirs) in enumerate(zip(lua[:GATE_VOICES], engine[:GATE_VOICES]), 1):
            if not isinstance(mine, dict) or not isinstance(theirs, dict):
                complete = False
                continue
            complete = complete and set(mine) == set(GATE_FIELDS[:3]) and set(theirs) == set(GATE_FIELDS)
            if require_synths:
                complete = (complete and mine.get("source") == theirs.get("source") == 0
                            and mine.get("running") == theirs.get("running") == theirs.get("voice_synth") == 1)
            expected = dict(mine)
            if type(mine.get("source")) is int and mine.get("running") in (0, 1):
                expected["voice_synth"] = int(mine["running"] == 1 and mine["source"] == 0)
            for field in GATE_FIELDS:
                a, b = expected.get(field), theirs.get(field)
                if type(a) is not int or type(b) is not int or (field in ("running", "voice_synth") and
                                                                (a not in (0, 1) or b not in (0, 1))):
                    complete = False
                elif a != b:
                    hits[(v, field)] = dict(voice=v, field=field, lua=a, engine=b)
        differences = hits if differences is None else {key: value for key, value in hits.items() if key in differences}
    wrong = [differences[key] for key in sorted(differences or {})] if isinstance(reads, (list,tuple)) and len(reads) == count else []
    return complete, wrong


def gate_voice_evidence(event):
    # Historical mismatch summaries can have been computed from a single surviving read.
    return gate_voice_readings(event.get("reads"), GATE_SETTLED_READS)


def gate_voices_read(mismatches):
    return mismatches is not None and all(m.get("voice") is not None for m in mismatches)


def gate_workload(event, applied=True):
    name, result = event["event"], event.get("result")
    if not isinstance(result, dict):
        return False
    if name.startswith("set load ("):
        scene = result.get("scene")
        keys, first = result.get("loaded_sets"), result.get("first_scene")
        if (not isinstance(keys, list) or not isinstance(scene, dict) or scene.get("scene") != "1"
                or not isinstance(scene.get("name"), str) or not isinstance(first, str)):
            return False
        faults, missing = set_shown_loaded(name[10:-1], keys, scene, first)
        return result.get("accepted") is True and result.get("completed") is True and not (faults or missing)
    if result.get("watch_armed") is not True:
        return False
    fast = name == "fast source switches"
    if result.get("completed") != ([70] if fast else [2, 12, 1]):
        return False
    # Source choices also change on a stopped voice. Both endpoints of these workloads are synths.
    for reads, count in ((result.get("start_voices"), 1), (event.get("reads"), GATE_SETTLED_READS)):
        if not gate_voice_readings(reads, count, require_synths=True)[0]:
            return False
    expected = [0, 1, 9, 11, 0, 1, 9, 11, 0, 1, 0] if fast else [0, 1, 11, 0]
    for voice in range(1, GATE_VOICES + 1):
        history = by_voice(result.get("source_history"), voice)
        if not isinstance(history, list) or not history:
            return False
        for row in history:
            if (not isinstance(row, list) or len(row) != 6 or type(row[0]) is not int
                    or any(type(flag) is not int for flag in row[4:]) or row[4:] != [1, int(row[0] == 0)]):
                return False
        sources = [row[0] for i, row in enumerate(history) if not i or row[0] != history[i-1][0]]
        if applied and sources != expected:
            return False
        if not applied:
            # Each observed source consumes its place in the dispatch order. Loss can skip places,
            # but a voice seen only on its initial synth has shown no applied switch.
            remaining = iter(expected)
            if not any(sources) or not all(source in remaining for source in sources):
                return False
    return True


def gate_deadline(event):
    """Compare each acquisition separately against three seconds from the observed drain."""
    def interval(value):
        return (isinstance(value, (list, tuple)) and len(value) == 2
                and all(type(x) in (float, int) and math.isfinite(x) for x in value) and value[0] <= value[1])

    drain, samples, times = (event.get(key) for key in ("drain_observed", "reads_3s", "read_times_3s"))
    if (not interval(drain) or not isinstance(samples, list) or not isinstance(times, list)
            or len(samples) != len(times) or not times):
        return NOT_YET, "repair timing unread"
    early, after, later_match = False, False, False
    qualified = len(samples) == 3
    wrong = set()
    previous = drain[1]
    for sample, bounds in zip(samples, times):
        if not interval(bounds) or bounds[0] < previous:
            return NOT_YET, "repair observation times incomplete or out of order"
        previous = bounds[1]
        complete, differences = gate_voice_readings([sample], 1)
        match = complete and not differences
        qualified = qualified and complete
        if complete and event.get("event") in GATE_SWITCH_EVENTS:
            # These commands switch sources on voices that stay active, ending on synth.
            qualified = qualified and all(v["source"] == 0 and v["running"] == 1 for v in sample[0])
        if bounds[1] <= drain[0] + 3:
            early = match
        elif bounds[0] >= drain[1] + 3:
            after = after or match
            if differences:
                wrong.update(m["voice"] for m in differences)
            if wrong and match:
                later_match = True
        elif differences:
            qualified = False  # the differing acquisition could have landed after the deadline
    if wrong:
        return FAILED, "%s differed after 3 s%s" % (
            ", ".join("voice %d" % v for v in sorted(wrong)), " and later matched" if later_match else "")
    if qualified and early and after:
        return PASSED, "matched before and after 3 s"
    return NOT_YET, "recovery by 3 s not established by complete readings on both sides"


def gate_event_text(event):
    complete, wrong = gate_voice_evidence(event)
    rise = event.get("df20_rise")
    return "%s: %s of %s lost, %s repairs, %d voices differing%s, DF20 %s" % (
        event["event"], counts_lost(event), event.get("lua_sent"), event.get("repairs"),
        len({m["voice"] for m in wrong}), "" if complete else ", incomplete voices",
        "+%s" % rise if rise is not None else "unread")


def hook_losses(hooks, with_hooks):
    """hook_cost's runs' losses by the engine's own count, with or without
    the rig's counting hooks."""
    return [run["engine_lost"] for run in (hooks or {}).get("runs", []) if bool(run.get("hooks")) == with_hooks]


def set_load_times(gated, unpaced):
    """A set load's time (its commands sent, then the gate's queue
    draining) with the gate at its settings against the window opened, as
    #1391's acceptance asks ("a set load is not made noticeably slower")."""
    def times(run):
        return {e["event"]: e for e in (run or {}).get("events", [])
                if e["event"].startswith("set load") and e.get("seconds") is not None}
    paced, opened = times(gated), times(unpaced)
    if not paced:
        return "a set load's time with the gate not measured"
    parts = []
    for name, event in sorted(paced.items()):
        text = "%s %.2f s and %.2f s draining with the gate" % (name, event["seconds"], event.get("drained_s") or 0)
        if name in opened:
            text += ", %.2f s and %.2f s with the window opened" % (opened[name]["seconds"],
                                                                     opened[name].get("drained_s") or 0)
        else:
            text += " (with the window opened not measured)"
        parts.append(text)
    return "a set load's time: " + "; ".join(parts)


def gate_1391(proof, gated, unpaced, raw=None, lateness=None, silent=None, hooks=None, evidence_commits=None):
    """#1391 on the device: with the counts proven (count_proof, each burst
    at the settings it was to run at), each of GATE_EVENTS with the gate
    at its own settings (GATE_SETTINGS, recorded) loses nothing by the
    in-band counts, needs no repair and leaves the engine's voices as
    Lua's; the unpaced run (the gate's window opened) loses commands, the
    checks repair them (repairs above 0) and the engine's voices are Lua's
    3 s after; and no trial of `silent` (section1391.silent_voices) leaves
    a voice differing after its settle (those that lost none of their own
    commands are named apart). Told, not judged:
    the raw loss with the checks off (`raw`, one trial per setting, beside
    the spread hook_cost measured), a hit's lateness behind a recall
    (`lateness`), the rig's hooks' cost (`hooks`, hook-cost.json) and a set
    load's time against the window opened; every part is told whatever the
    verdict. Saved confirmation evidence must come from one known commit."""
    proved, proof_text = count_proof(proof)
    told = []
    spread, hooked = hook_losses(hooks, False), hook_losses(hooks, True)
    if (raw or {}).get("windows"):
        trials = []
        for row in raw["windows"]:
            settings = row.get("settings") or {}
            checks = {False: "off", True: "on"}.get(settings.get("checks"), "unrecorded")
            events = ", ".join("%s %s of %s lost in %.2f s" % (e["event"], counts_lost(e), e.get("lua_sent"),
                                                              e.get("seconds") or 0) for e in row["events"])
            trials.append("at %s a window, refill %s, checks %s: %s" % (
                settings.get("window") or row.get("window") or "unrecorded",
                settings.get("refill") or "unrecorded", checks, events))
        told.append("raw loss, one trial each window and refill (the switches about %s commands): %s; %s" % (
            max([e.get("lua_sent") or 0 for row in raw["windows"] for e in row["events"]] or [0]),
            "; ".join(trials),
            ("the raw trials include the rig's counting hooks; the separate hook-cost trials measured "
             "%d to %d lost by the engine's own count in 7.3's switches over %d runs with the hooks "
             "(%d to %d without; hook-cost.json)" % (
                 min(hooked), max(hooked), len(hooked), min(spread or [0]), max(spread or [0])))
            if hooked else "the run-to-run spread not measured"))
    if lateness:
        detail = lateness.get("text") or "unread"
        if lateness.get("measurement") != "arrival_phase":
            detail = "legacy grid phase; whole-step delay ambiguous: " + detail.replace("latest hit", "phase offset")
        told.append("seven-voice recall arrivals: " + detail)
    if spread:
        told.append("the rig's counting hooks' cost: 7.3's switches lost %s without the hooks and %s with them, by "
                    "the engine's own count (hook-cost.json)" % (spread, hook_losses(hooks, True)))
    else:
        told.append("the hooks' cost not measured")
    unpaced_unset = settings_problems("the unpaced run", unpaced.get("settings"), UNPACED_SETTINGS) if unpaced else []
    if unpaced_unset:
        unpaced = None
    told.append(set_load_times(gated, unpaced))
    if not proved:
        return NOT_YET, "the counts are not proven: " + proof_text + ". " + "; ".join(told)
    unset = settings_problems("the gated run", (gated or {}).get("settings"), GATE_SETTINGS)
    if unset:
        return NOT_YET, "; ".join(unset) + ". " + "; ".join(told)
    if evidence_commits is not None and len(evidence_commits) == 3:
        commits = set(evidence_commits.values())
        if len(commits) != 1 or None in commits:
            return NOT_YET, "the confirmation needs one recorded device commit: %s. %s" % (
                ", ".join("%s %s" % (name, value or "unrecorded") for name, value in evidence_commits.items()),
                "; ".join(told))
    events = [e for e in (gated or {}).get("events", []) if e["event"] in GATE_EVENTS]
    present = {e["event"] for e in events}
    missing = [name for name in GATE_EVENTS if name not in present]
    problems, pending = [], list(unpaced_unset)
    if missing:
        pending.append("not run with the gate on: " + ", ".join(missing))
    for event in events:
        name = event["event"]
        if not gate_workload(event):
            pending.append("%s: named workload unconfirmed" % name)
        if counts_lost(event) is None or not event.get("lua_sent"):
            pending.append("%s: counts unread" % name)
        elif counts_lost(event):
            problems.append("%s: %d commands lost" % (name, counts_lost(event)))
        if event.get("repairs") is None:
            pending.append("%s: repairs unread" % name)
        elif event["repairs"]:
            problems.append("%s: %d repairs" % (name, event["repairs"]))
        complete, wrong = gate_voice_evidence(event)
        if not complete:
            pending.append("%s: voices unread" % name)
        if wrong:
            problems.append("%s: the engine's voices differ from Lua's: %s" % (name, wrong))
    texts = ["with the gate on: " + "; ".join(gate_event_text(event) for event in events)]
    sent = sum(event.get("lua_sent") or 0 for event in events)
    if not problems and not pending:
        trials = "one trial of each event" if len(events) == len(present) else "%d trials" % len(events)
        texts.append("%s: %d commands with none lost rule out a loss at more than %.2f %% of "
                     "commands at %.0f %% (commands lost one by one; a loss bunched in one moment is not ruled out "
                     "by these observations)" % (trials, sent, ruled_out_rate(sent) * 100, RULE_OUT_CONFIDENCE * 100))
    events_open = (unpaced or {}).get("events")
    if not events_open:
        if not unpaced_unset:
            pending.append("the unpaced run (the repairs) not made")
    else:
        required = ("set load (cuts)", "fast source switches", "all seven at once")
        missing = set(required) - {e["event"] for e in events_open}
        if missing:
            pending.append("unpaced workloads missing: " + ", ".join(sorted(missing)))
        totals = []
        for event in events_open:
            name = event["event"]
            if name not in required or not gate_workload(event, applied=False):
                pending.append("unpaced workload unconfirmed: %s" % name)
                if name not in GATE_SWITCH_EVENTS:
                    continue
                # Missing switch setup cannot erase the measured counts or timed differences.
            timed, detail = gate_deadline(event)
            texts.append("unpaced %s: %s" % (name, detail))
            if timed == FAILED:
                problems.append(detail)
            elif timed == NOT_YET:
                pending.append(detail)
            lost, repaired = counts_lost(event), event.get("repairs")
            if lost is None or not event.get("lua_sent") or repaired is None:
                pending.append("unpaced: counts or repairs unread for %s" % name)
            else:
                totals.append((lost, repaired))
        if totals:
            lost, repaired = map(sum, zip(*totals))
            texts.append("unpaced: %d commands lost, %d repairs" % (lost, repaired))
            if lost <= 0:
                pending.append("the unpaced run lost nothing, so no repair was shown")
            elif not repaired and len(totals) == len(events_open) and not missing:
                problems.append("the checks did not repair the unpaced run's loss in 3 s")
    if silent and silent.get("trials"):
        window = silent.get("window")
        wanted = dict(GATE_SETTINGS, window=window)
        if window == OPEN_GATE_WINDOW:
            wanted = UNPACED_SETTINGS
        silent_unset = settings_problems("the silent-voice run", silent.get("settings"), wanted)
        if silent_unset:
            pending.extend(silent_unset)
            silent = None
    if silent and silent.get("trials"):
        texts.append("window %s, all seven at once %d times" % (silent["window"], len(silent["trials"])))
        for index, trial in enumerate(silent["trials"], 1):
            complete, wrong = gate_voice_evidence(trial)
            gaps, repairs, unseen = trial.get("gaps"), trial.get("repairs"), trial.get("unseen")
            readings = {"gaps": gaps, "repairs": repairs, "unseen": unseen}
            missing = [name for name, value in readings.items() if value is None]
            voices = sorted({m["voice"] for m in wrong})
            if not complete:
                missing.append("voices")
            if missing:
                pending.append("trial %d of all seven at once: unread %s" % (index, ", ".join(missing)))
            texts.append("trial %d: voices differing after the settle %s, none of their commands lost %s "
                         "(voice bucket losses %s, repairs %s)" % (
                             index, voices, unseen, gaps[:7] if gaps is not None else None, repairs))
            if voices:
                problems.append("trial %d of all seven at once: %s held otherwise by the engine after the settle" % (
                    index, ", ".join("voice %d" % v for v in voices)))
    if problems or pending:
        return (FAILED if problems else NOT_YET), "; ".join(problems + pending + texts + [proof_text] + told)
    return PASSED, "; ".join(texts + [proof_text] + told)


def virtual_midi(evidence):
    """Technique 4, judged only from its captured MIDI, hit receipts and restoration readbacks."""
    import technique4
    return technique4.evaluate(evidence)
