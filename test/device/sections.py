"""The device rig's steps, section by section of the hardware check (#6),
and its proof: each technique shown failing on a broken input before it is
used for a verdict. Each step is a function of a Rig (rig.py); STEPS maps
`rig.sh step <name>` to it. See docs/notes/test-harness/device-rig.md.
"""
import hashlib
import json
from pathlib import Path
import os
import re
import time

import consoles
import judge
import norns
import startup
import wavmeasure

# sclang text the proof sends: a click (one impulse at half scale) and a
# 30 ms gap in whatever plays (the output replaced by itself times an
# envelope through 0), each a synth at the root node's tail, after
# Strata's master, freed by its own envelope
INJECT_CLICK = ("{ var e = Line.kr(1, 1, 0.05, doneAction: 2); (Impulse.ar(0) * 0.5 * e) ! 2 }"
                ".play(RootNode(Crone.server), 0, nil, \\addToTail); postln(\"rig: injected click\")")
# a pair of clicks exactly 1 s apart (a sample-timed delay in the server):
# the proof finds both, the interval telling them from the music's own
INJECT_PAIR = ("{ var e = Line.kr(1, 1, 1.1, doneAction: 2); var t = Impulse.ar(0); "
               "((t + DelayN.ar(t, 1.0, 1.0)) * 0.5 * e) ! 2 }"
               ".play(RootNode(Crone.server), 0, nil, \\addToTail); postln(\"rig: injected pair\")")
# a marking click, then 1 s later a 30 ms gap in whatever plays
INJECT_GAP = ("{ var g = EnvGen.ar(Env([1, 1, 0, 0, 1], [1.0, 0.002, 0.03, 0.002]), doneAction: 2); "
              "ReplaceOut.ar(0, (In.ar(0, 2) * g) + (Impulse.ar(0) * 0.5)); Silent.ar }"
              ".play(RootNode(Crone.server), 0, nil, \\addToTail); postln(\"rig: injected gap\")")
PAIR_INTERVAL_S, PLACE_TOLERANCE_S = 1.0, 0.005
# the probe's target broken on purpose: voice 4's mix stage and the first
# other persistent node (an effectKeys synth) freed; a reload rebuilds both
BREAK_ENGINE = """(
var e = Crone.engine, s = e.instVarAt(e.class.instVarNames.indexOf('synths')), k;
k = e.effectKeys.detect({ arg key; s[key].isKindOf(Node) and: { key.asString.beginsWith("voiceMix").not } });
s['voiceMix3'].free; s[k].free;
postln("rig: broke " ++ k);
)"""


def pair_found(clicks, interval=PAIR_INTERVAL_S, tolerance=PLACE_TOLERANCE_S):
    """The injected pair in a channel's clicks ((t, size)): exactly two,
    `interval` apart; else None."""
    if len(clicks) != 2:
        return None
    first, second = sorted(t for t, _ in clicks)
    return (first, second) if abs(second - first - interval) <= tolerance else None


def gap_after_mark(clicks, dropouts, delay=PAIR_INTERVAL_S, tolerance=2 * PLACE_TOLERANCE_S):
    """The injected gap: a dropout starting `delay` after one of the
    clicks (its mark); (mark, gap) or None."""
    for mark, _ in clicks:
        for start, _ in dropouts:
            if abs(start - mark - delay) <= tolerance:
                return mark, start
    return None


def channels_clean(summary):
    return all(not c["clicks"] and not c["dropouts"] and not c["flat_tops"]["runs"] for c in summary["channels"])


def proof(rig, commit=None, drafts=None):
    """Each technique shown failing on purpose: the start-up checks on a
    commit the device does not hold and on an engine file newer than
    sclang; the ears on a muted voice, an injected click and an injected
    gap; the eyes on a box the script did not draw; the console scan on
    injected fault lines."""
    section = "proof"
    commit = commit or startup.git("rev-parse", "HEAD").decode().strip()
    out = {}
    # the start-up checks: the commit before (its files differ) must fail
    other = startup.git("rev-parse", commit + "~1").decode().strip()
    checks = startup.run(rig.device, other, drafts, put_back=False, original=rig.outside_original())
    failed = [c["name"] for c in checks if not c["ok"]]
    out["startup_wrong_commit_fails"] = {"failed": failed, "proved": failed == ["dust/code/strata holds %s, file for "
                                                                         "file" % other[:8]]}
    rig.log("proof: a check against %s fails: %s" % (other[:8], failed))
    # an engine file written after sclang started must fail even with an
    # old mtime (device.sh push sets the commit's time), and a restart clear it
    rig.device.ssh("touch -d 2001-01-01 dust/code/strata/lib/engine/StrataUtil.sc")
    checks = startup.run(rig.device, commit, drafts, put_back=False, original=rig.outside_original())
    stale = [c["name"] for c in checks if not c["ok"]]
    rig.restart()
    checks = startup.run(rig.device, commit, drafts, put_back=False, original=rig.outside_original())
    fresh = [c["name"] for c in checks if not c["ok"]]
    out["startup_stale_engine_fails"] = {"failed_touched": stale, "failed_after_restart": fresh,
                                         "proved": stale == ["sclang started after every .sc on the device last "
                                                             "changed (ctime)"] and not fresh}
    rig.log("proof: a touched engine file fails %s; after the restart: %s" % (stale, fresh or "none"))
    # the ears
    paths = rig.listen(section)
    rig.load_script()
    rig.report("rig.start_all(); rig.mute_all(false); rig.status()", "status")
    time.sleep(4)
    _, playing = rig.record(6, "proof-playing", section)
    rig.report("rig.mute_all(true); rig.status()", "status")
    time.sleep(1.5)
    _, muted = rig.record(4, "proof-muted", section)
    rig.report("rig.mute_all(false); rig.stop_all(); rig.status()", "status")
    out["playing_not_silent"] = {"silent": [c["silent"] for c in playing["channels"]],
                                 "rms_db": [c["rms_db"] for c in playing["channels"]]}
    out["muted_reads_silent"] = {"silent": [c["silent"] for c in muted["channels"]],
                                 "rms_db": [c["rms_db"] for c in muted["channels"]],
                                 "proved": all(c["silent"] for c in muted["channels"])
                                 and not any(c["silent"] for c in playing["channels"])}
    time.sleep(4)  # the voices' releases end
    # the wall clock places an injection only to within jack_rec's start (1-2
    # s after the call): the pair's interval and the gap's mark place them
    handle = rig.record_start(6, "proof-click")
    time.sleep(3)
    injected_at = time.time()
    rig.device.sc(INJECT_PAIR, wait=1)
    _, click = rig.record_finish(handle, section)
    found = [c["clicks"] for c in click["channels"]]
    places = [pair_found(c) for c in found]
    out["injected_click_found"] = {"clicks": found, "pairs": places,
                                   "called_at_s": round(injected_at - handle["started"], 2),
                                   "proved": all(places)}
    rig.report("rig.start_all(); rig.status()", "status")
    time.sleep(4)
    handle = rig.record_start(6, "proof-gap")
    time.sleep(3)
    injected_at = time.time()
    rig.device.sc(INJECT_GAP, wait=1)
    _, gap = rig.record_finish(handle, section)
    found = [c["dropouts"] for c in gap["channels"]]
    places = [gap_after_mark(c["clicks"], c["dropouts"]) for c in gap["channels"]]
    # the gap is exact zeros (the output times 0): the zero-run check finds it too
    zero_places = [gap_after_mark(c["clicks"], c.get("zero_runs") or []) for c in gap["channels"]]
    out["injected_gap_found"] = {"dropouts": found, "clicks": [c["clicks"] for c in gap["channels"]],
                                 "places": places, "zero_runs": [c.get("zero_runs") for c in gap["channels"]],
                                 "zero_run_places": zero_places,
                                 "called_at_s": round(injected_at - handle["started"], 2),
                                 "proved": all(places) and all(zero_places)}
    rig.report("rig.stop_all(); rig.status()", "status")
    # the same click at the jacks (crone's output: norns' reverb rings after it)
    rig.report("rig.stop_all(); rig.status()", "status")
    time.sleep(4)
    handle = rig.record_start(6, "proof-click-jacks", ports=["crone:output_1", "crone:output_2"])
    time.sleep(3)
    rig.device.sc(INJECT_CLICK, wait=1)
    _, jacks = rig.record_finish(handle, section)
    out["injected_click_at_the_jacks"] = {"clicks": [len(c["clicks"]) for c in jacks["channels"]]}
    # the eyes: a plain frame, then one with a box the calls do not hold
    plain = rig.capture("proof-main", section, "plain")
    marked = rig.capture("proof-main-marked", section, "marked", mark=True)
    out["screen_plain"] = {"flagged": plain["flagged"], "unexplained": plain["unexplained"],
                           "explained_pixels": plain["explained_pixels"]}
    out["screen_marked_flagged"] = {"flagged": marked["flagged"],
                                    "mark": marked["mark"], "proved": judge.pixel_mark(marked) is True}
    # the consoles: injected fault lines must be found
    rig.device.lua('print("alloc failed (the rig\'s injected line)")', wait=1)
    rig.device.sc('postln("grey count error (the rig\'s injected line)")', wait=1)
    time.sleep(1)
    paths, found = rig.quiet()
    kinds = sorted({kind for _, kind, line in found if "injected line" in line})
    out["console_faults_found"] = {"kinds": kinds, "proved": kinds == ["alloc failed", "grey count"],
                                   "other_lines": [(f, k, l) for f, k, l in found if "injected line" not in l]}
    # the engine probe: voice 4's mix stage and one other persistent node
    # freed on purpose must read as missing (not counted as recurrences);
    # Strata loaded again, the probe reads whole
    reply = rig.device.sc(BREAK_ENGINE, wait=3, until="rig: broke")
    freed = re.findall(r"rig: broke (\S+)", reply)
    broken = rig.probe_engine(section, note=False)
    rig.load_script()
    whole = rig.probe_engine(section, note=False)
    out["probe_found_broken"] = {"freed": ["voiceMix3"] + freed, "probe": broken, "after_reload": whole,
                                 "engine_broken": startup.engine_broken(broken),
                                 "proved": bool(freed) and broken["missing"] == [3] and freed[0] in broken["nodes"]
                                 and startup.engine_broken(whole) is None}
    path = rig.save_json(section, "proof", out)
    rig.log("proof written to %s:\n%s" % (path, json.dumps({k: v.get("proved") for k, v in out.items()}, indent=1)))
    return 0 if all(v.get("proved", True) for v in out.values()) else 1


# save_buffer(8) and, in the same Lua turn, what it did: "sent <number> <path>" (the save it queued, the newest of
# pending_saves) or "refused <why>" (Strata refused it, so nothing was queued and no engine command went)
SOAK_SAVE_SEND = ('(function() local ok, why = save_buffer(8); local b = rig.state().buffers[8]; '
                  'local last = b.pending_saves[#b.pending_saves]; '
                  'if ok and last then return "sent " .. last.number .. " " .. last.path end; '
                  'return "refused " .. tostring(why) end)()')
SOAK_SAVE_PENDING = ('(function() for _, s in ipairs(rig.state().buffers[8].pending_saves) do '
                     'if s.number == %d then return "pending" end end; return "ended" end)()')


def soak_save(rig, polls=240):
    """6.1's long save of slot 8 (#2050): {"save": what the soak saw,
    "save_s": seconds until it ended, or None}, and a `problem` when Strata
    refused it (never pending) or it ended with no file at its path (the
    engine failed it: a failed save writes nothing, and its path was new
    when it was sent). Only a save seen pending, then ended with its file
    there, counts as done (judge.soak_load_done)."""
    began = time.time()
    reply = rig.device.lua_value(SOAK_SAVE_SEND)
    kind, _, rest = reply.partition(" ")
    if kind != "sent":
        why = rest or reply
        return {"save": {"sent": False, "why": why}, "save_s": None, "problem": "save refused: %s" % why}
    number, _, path = rest.partition(" ")
    save = {"sent": True, "number": int(number), "path": path}
    for _ in range(polls):
        if rig.device.lua_value(SOAK_SAVE_PENDING % save["number"]) == "ended":
            out = {"save": save, "save_s": round(time.time() - began, 2)}
            save["file"] = rig.device.lua_value("util.file_exists(%s)" % norns.lua_quote(path)) == "true"
            if not save["file"]:
                out["problem"] = "save %d of buffer 8 failed: no file at %s" % (save["number"], path)
            return out
        time.sleep(0.25)
    return {"save": save, "save_s": None}


def soak(rig, minutes, loads=3, section="6", set_key="tide", sample_every=10.0, listen_every=300.0,
         reload_capture_id=None):
    """A soak (section 6; technique 7): the set `set_key` loaded (its scene
    tour on), the patterns playing (K2 on SEQ), for `minutes`, with `loads`
    long loads and saves of buffer 8 spread through it; a sample every
    `sample_every` s (the JACK load and xruns, each process's CPU and
    resident size, the temperature, the dropped datagrams), 10 s of
    Strata's output every `listen_every` s (silent? clicks, dropouts), both
    consoles throughout. Passes: the same sclang and scsynth throughout,
    never silent, no fault line in either console. Its set load and slot
    writes run only inside the set-aside window (#1792)."""
    import section3
    if set_key or loads:
        norns.require_window(rig, "soak")
    signals = section3.make_signals(rig)
    before_saves = section3.saved_paths_before(rig)
    rig.listen(section)
    if set_key:
        rig.report('rig.state().lib.factory.load("%s"); rig.status()' % set_key, "status")
        for _ in range(120):
            if rig.device.lua_value("rig.state().lib.factory.loading()") == "false":
                break
            time.sleep(1)
        scene = rig.scene()
        if scene.get("scene") != "1" or set(scene.get("running", "0")) == {"0"}:
            # a refused load (its reason is in matron's console) leaves nothing playing: no soak
            paths, _ = rig.quiet()
            raise norns.RigError("%s did not load (scene %s, voices %s): see %s" % (
                set_key, scene.get("scene"), scene.get("running"), paths[0]))
    rig.report('rig.goto_page("SEQ"); if not rig.state().pattern_playing then rig.press(2) end; '
               'rig.goto_page("MAIN"); rig.status()', "status")
    start = time.time()
    samples, listens, events, recordings = [], [], [], []
    previous = rig.sample()
    # the first read's xruns are every one since the counter was last read: not the soak's
    previous["xruns_before_soak"] = previous.pop("xruns", None)
    samples.append(previous)
    load_times = [start + (index + 0.5) * minutes * 60 / max(1, loads) for index in range(loads)]
    next_listen = start + 60
    while time.time() - start < minutes * 60:
        moment = time.time()
        if load_times and moment >= load_times[0]:
            load_times.pop(0)
            began = time.time()
            rig.report('load_buffer(8, "%s"); rig.status()' % signals["long"], "status")
            try:
                loaded = section3.wait_loaded(rig, 8, limit=120)
                load_s = round(time.time() - began, 2)
                events.append(dict({"t": round(began - start), "load_s": load_s, "loaded": loaded}, **soak_save(rig)))
            except Exception as problem:  # noqa: BLE001 - recorded as the soak's event
                events.append({"t": round(began - start), "problem": str(problem)[:200]})
            rig.log("soak: load and save %s" % events[-1])
        if moment >= next_listen:
            next_listen += listen_every
            # an xrun read just before and just after the recording: jack_rec
            # joining and leaving JACK's graph makes xruns, counted as the
            # rig's within consoles.RECORDER_EDGE_S of its start or stop (attribute_xruns)
            previous = bracket(rig, previous, samples, start)
            began = time.time()
            local, summary = rig.record(10, "soak-%04d" % int(moment - start), section, keep=True)
            recordings.append((began, time.time()))
            time.sleep(3.0)
            previous = bracket(rig, previous, samples, start)
            clicks = [len(c["clicks"]) for c in summary["channels"]]
            if not any(clicks):
                os.remove(local)
            listens.append({"t": round(moment - start), "silent": [c["silent"] for c in summary["channels"]],
                            "rms_db": [c["rms_db"] for c in summary["channels"]], "clicks": clicks,
                            "dropouts": [len(c["dropouts"]) for c in summary["channels"]],
                            "zero_runs": [len(c.get("zero_runs") or []) for c in summary["channels"]],
                            "flat_tops": [c["flat_tops"]["runs"] for c in summary["channels"]]})
        try:
            previous = rig.sample(previous)
            previous["t_rel"] = round(previous["t"] - start, 1)
            samples.append(previous)
            scene = rig.scene()
            previous["scene"], previous["patterns"] = scene.get("scene"), scene.get("patterns")
            # a hand on the controls: through the pages and back, a field turned and put back
            rig.report("rig.turn(1, 1); rig.turn(3, 1); rig.turn(3, -1); rig.turn(1, -1); rig.status()", "status")
        except Exception as problem:  # noqa: BLE001 - a missed sample is noted
            samples.append({"t": time.time(), "t_rel": round(time.time() - start, 1), "error": str(problem)[:200]})
        time.sleep(max(0.0, sample_every - (time.time() - moment)))
    observation = {}
    paths, faults = rig.quiet(observation)
    saves = section3.remove_new_saves(rig, before_saves)
    good = [s for s in samples if "error" not in s]
    pids = {key: sorted({s.get(key + "_pid") for s in good}) for key in ("sclang", "scsynth", "matron")}
    summary = {**consoles.summarize(good), **observation}
    summary["xruns"] = consoles.attribute_xruns(good, recordings)
    summary["rss_growth_kb"] = {"matron_lua": summary.get("matron_lua_growth_kb"),
                                "matron": summary.get("matron_rss_growth_kb"),
                                "scsynth": summary.get("scsynth_rss_growth_kb"),
                                "sclang": summary.get("sclang_rss_growth_kb")}
    summary.update({"minutes": minutes, "set": set_key, "pids": pids, "events": events, "listens": listens,
                    "recordings": recordings, "recordings_kind": "start-stop",
                    "faults": faults, "consoles": paths, "saves_removed": saves,
                    "sample_errors": [s for s in samples if "error" in s],
                    "cpu_max": {key: max((s.get(key + "_cpu") or 0) for s in good) for key in ("matron", "scsynth",
                                                                                               "sclang")}})
    verdict, what = judge.soak(summary)
    summary["verdict"] = verdict
    if section == "L10":
        summary["engine_broken"] = rig.engine_broken
    if reload_capture_id:
        summary["reload_capture_id"] = reload_capture_id
    sample_text = json.dumps(samples)
    summary["samples_sha256"] = hashlib.sha256(sample_text.encode("utf-8")).hexdigest()
    rig.write_evidence(section, "soak-samples.json", sample_text)
    rig.save_json(section, "soak", summary)
    rig.log("soak: %s %s" % (verdict, json.dumps({k: summary[k] for k in ("pids", "jack_cpu_max", "xruns", "temp_max",
                                                                         "df20_rise", "cpu_max", "rss_growth_kb")})))
    if section == "6":
        rig.verdict("6.1", verdict, what, evidence="6/soak.json, 6/soak-samples.json, 6/matron-*.txt, 6/sclang-*.txt")
    return 0 if verdict == "PASSED" else 1


OLD_WINDOW_TAIL_S = 3.0  # a soak before round 2 kept each window to 3 s after its recording returned


def recording_edges(summary):
    """Each recording's (start, stop) from a soak's summary; an older one
    kept its window to 3 s after the stop."""
    tail = 0.0 if summary.get("recordings_kind") == "start-stop" else OLD_WINDOW_TAIL_S
    return [(start, end - tail) for start, end in summary.get("recordings") or []]


def soak_sample_file(rig, section, summary):
    """Find the capture bound to this summary, including a displaced archive."""
    from rig import kept_versions
    name = os.path.join(section, "soak-samples.json")
    candidates = [name] + [path for _, path in kept_versions(rig.out, name)]
    digest = summary.get("samples_sha256")
    if digest is not None:
        for path in candidates:
            try:
                if hashlib.sha256(Path(rig.out, path).read_bytes()).hexdigest() == digest:
                    return path
            except OSError:
                continue
        return None
    # Historical summaries have neither an ID nor a digest. Require one
    # unambiguous recorded commit and date, including missing archived files.
    runs = rig.read_json("runs.json", {})
    origin = runs.get(os.path.join(section, "soak.json")) or {}
    if not origin.get("commit") or not origin.get("date"):
        return None
    archive = re.compile(re.escape(name[:-5]) + r"-\d{8}-\d{6}(?:-\d+)?\.json")
    matches = [path for path, run in runs.items() if (path == name or archive.fullmatch(path))
               and run.get("commit") == origin["commit"] and run.get("date") == origin["date"]]
    if len(matches) == 1 and matches[0] in candidates and os.path.isfile(os.path.join(rig.out, matches[0])):
        return matches[0]


def rejudge_soak(rig, section="6"):
    """Reattribute the xruns from the summary's own raw sample intervals."""
    soak_file = os.path.join(section, "soak.json")
    summary = rig.read_json(soak_file, None)
    if summary is None:
        raise norns.RigError("no soak in %s/ to judge again" % section)
    path = soak_sample_file(rig, section, summary)
    samples = rig.read_json(path, None) if path else None
    evidence = [soak_file]
    if path:
        evidence.append(path)
    kept = [s for s in samples if isinstance(s, dict) and "error" not in s] if isinstance(samples, list) else []
    good = consoles.xrun_reads(kept)
    if len(good) >= 2:
        # every sample the live soak kept, as it reads them: its failed in-band reads included (#2032)
        summary["xruns"] = consoles.attribute_xruns(kept, recording_edges(summary))
        verdict, what = judge.soak(summary)
    else:
        message = "no usable matching %s/soak-samples.json for this soak" % section
        rig.log("6.1: " + message)
        verdict, what = judge.soak(summary)
        if verdict != judge.FAILED:
            verdict = judge.NOT_YET
        what += "; " + message
    rig.save_json(section, "soak-rejudged", {"xruns": summary.get("xruns"), "verdict": verdict, "what": what},
                  run=rig.run_of(soak_file, soak_file))
    import rejudge
    derived = os.path.join(section, "soak-rejudged.json")
    kept = rejudge.grouped_observations(rig, "6.1", evidence, summary=soak_file, derived=derived)
    rig.verdict("6.1", verdict, what, evidence=", ".join(evidence + [derived]), judged_from=evidence, kept=kept)
    return 0


def bracket(rig, previous, samples, start):
    """One sample more (an xrun read), at a recording's edge."""
    try:
        previous = rig.sample(previous)
        previous["t_rel"] = round(previous["t"] - start, 1)
        samples.append(previous)
    except Exception as problem:  # noqa: BLE001 - a missed sample is noted
        samples.append({"t": time.time(), "t_rel": round(time.time() - start, 1), "error": str(problem)[:200]})
    return previous


STEPS = {"proof": proof, "rejudge_soak": rejudge_soak}

import section17  # noqa: E402
import section3  # noqa: E402

STEPS.update({"take_save": section3.take_save, "pitch_44k": section3.pitch_44k, "long_save": section3.long_save,
              "restored": section3.restored, "save_latency": section3.save_latency})
STEPS.update({"first_run": section17.first_run, "tour_stop": section17.tour_stop,
              "preset_reload": section17.preset_reload, "restore": section17.restore,
              "each_set": section17.each_set, "lost_replies": section17.lost_replies,
              "drops_by_event": section17.drops_by_event, "karplus_level": section17.karplus_level,
              "judge_each_set": section17.judge_each_set})

import section8_load
import section7  # noqa: E402

STEPS["record_load"] = section8_load.record_load
STEPS.update({"proof6": section7.proof, "tier": section7.tier, "cm3": section7.cm3, "save_take": section7.save_take, "halo": section7.halo,
              "load_xruns": section7.load_xruns, "type_costs": section7.type_costs})

import section8  # noqa: E402

STEPS.update({"setup_slot_length": section8.setup_slot_length, "file_start": section8.file_start})


def recorder_cost(rig, seconds="300", playing="0"):
    """What the recorder itself costs in xruns (phase 1's
    edge xruns): Strata loaded and silent, no voice running (playing "1": the seven
    voices playing throughout, so "idle" is playing without the recorder);
    60 s idle read every 10 s, then a recording of `seconds`: each second
    for its first 30 s, every 10 s in its middle, each second for 30 s after
    it ends. The figures go to xruns/recorder-cost[-playing].json
    (judge.recorder_window)."""
    seconds = float(seconds)
    rig.report("rig.stop_all(); rig.mute_all(false); %s rig.status()" % (
        "rig.start_all();" if playing == "1" else ""), "status")
    time.sleep(3)
    reads = []

    def read_until(at, every, phase, since):
        while time.time() < at:
            time.sleep(max(0.0, min(every, at - time.time())))
            reads.append((round(time.time() - since), section7.xrun_count(rig), phase))
    section7.xrun_count(rig)
    began = time.time()
    read_until(began + 60, 10, "idle", began)
    handle = rig.record_start(seconds, "recorder-cost")
    started = handle["started"]
    read_until(started + 30, 1, "start", started)
    read_until(started + seconds - 5, 10, "middle", started)
    handle["process"].wait(timeout=seconds + 60)
    stopped = time.time()
    read_until(stopped + 30, 1, "stop", stopped)
    local, _ = rig.record_finish(handle, "xruns", analyze=False)
    os.remove(local)
    if playing == "1":
        rig.report("rig.stop_all(); rig.status()", "status")
    out = dict(judge.recorder_window(reads), seconds=seconds, reads=reads, playing=playing == "1")
    rig.save_json("xruns", "recorder-cost" + ("-playing" if playing == "1" else ""), out)
    rig.log("recorder cost: %s" % {k: v for k, v in out.items() if k != "reads"})
    return 0


STEPS["recorder_cost"] = recorder_cost

import technique3  # noqa: E402

STEPS["proof3"] = technique3.proof

import technique4  # noqa: E402

STEPS.update({"proof4": technique4.proof, "judge_proof4": technique4.rejudge})

import technique5  # noqa: E402

STEPS["proof5"] = technique5.proof

import section8_timing  # noqa: E402
import link_clock  # noqa: E402

STEPS["link_clock"] = link_clock.link_clock
STEPS["record_timing"] = section8_timing.record_timing

import section1388  # noqa: E402

STEPS.update({"load_steps": section1388.load_steps, "judge_load_steps": section1388.judge_load_steps,
              "socket_buffers": section1388.socket_buffers, "load_steps_proof": section1388.load_steps_proof,
              "load_gaps": section1388.load_gaps,
              "judge_load_gaps": section1388.judge_load_gaps})

import landing10  # noqa: E402

STEPS.update({"reloads": landing10.reloads, "judge_reloads": landing10.judge_reloads,
              "soak_after_reload": landing10.soak_after_reload,
              "backups_and_restore": landing10.backups_and_restore, "judge_backups": landing10.judge_backups, "pixels": landing10.pixels})

import late  # noqa: E402

STEPS.update({"late_load_start": late.late_load_start, "late_take": late.late_take})

import section4  # noqa: E402

STEPS.update({"freeze_hold": section4.freeze_hold, "loop_region": section4.loop_region,
              "variation": section4.variation, "filter_sends": section4.filter_sends})

import section1391  # noqa: E402

STEPS.update({"count_proof": section1391.count_proof, "gated": section1391.gated,
              "raw_loss": section1391.raw_loss, "unpaced": section1391.unpaced,
              "recall_lateness": section1391.recall_lateness, "hook_cost": section1391.hook_cost,
              "silent_voices": section1391.silent_voices})

import trace1391  # noqa: E402

STEPS.update({"socket_trace": trace1391.socket_trace})

import section13  # noqa: E402

STEPS["voice_preset"] = section13.voice_preset

import section12  # noqa: E402

STEPS["transients_time"] = section12.transients_time

import section16  # noqa: E402

STEPS.update({"reverb_hold": section16.reverb_hold, "reverb_moves": section16.reverb_moves,
              "reverb_transitions": section16.reverb_transitions, "reverb_cost": section16.reverb_cost,
              "reverb_standard": section16.reverb_standard})


# The steps that load a set or switch sources (#1391): run with the in-band
# counts on, so a FAILED verdict says whether commands were lost in it
COUNTED = frozenset(("first_run", "tour_stop", "each_set", "cm3", "halo", "preset_reload", "late_load_start",
                     "late_take", "freeze_hold", "loop_region", "variation", "filter_sends", "reverb_hold",
                     "reverb_moves", "reverb_transitions", "reverb_cost", "reverb_standard"))


# The steps that load a factory set or load, record into, save or clear a
# buffer slot that can be the player's (#1792): each refuses outside the
# rig's set-aside window (norns.require_window) before it reaches the device,
# as the soak does. drops_by_event, socket_trace and gated refuse only when
# their events write (WINDOW_EVENTS, a cuts trace, a set load). first_run,
# backups_and_restore and record_load open their own window; file_start,
# record_timing and the sliced Link fixture use an empty slot only and keep
# its files; transients_time and proof5 check the window themselves
WINDOWED = frozenset(("take_save", "pitch_44k", "long_save", "save_latency", "tour_stop", "each_set", "drops_by_event",
                      "preset_reload", "cm3", "save_take", "halo", "load_xruns", "socket_trace", "gated", "raw_loss",
                      "unpaced", "late_load_start", "late_take", "freeze_hold", "loop_region", "variation",
                      "filter_sends", "load_steps", "load_steps_proof", "load_gaps", "soak_after_reload",
                      "tier", "proof6"))  # Strata's performance.data, in the first-run folder only (#2049)


# The steps that set the player's data folder aside themselves (device.sh set-aside, which refuses while any kept
# folder is on the device): each needs the player's folder in place and no window open, and refuses otherwise
# before set-aside runs, recording no verdict (norns.require_no_window). first_run leaves its window open for the
# windowed steps; backups_and_restore and record_load close their own
OPENS_WINDOW = frozenset(("first_run", "backups_and_restore", "record_load"))


# The steps that measure sound: run with the scene tour and the patterns
# stopped (a set's tour recalls scenes, a fade it started sets a voice's
# type at its end, its patterns start voices: each sounds in a measure) and
# put back after (late.quiet_strata). Every other step is named in
# LEAVE_PLAYING: it plays a set its own way, reloads the script or measures
# no sound. A new step must be in one of the two (a test checks)
QUIET = frozenset(("file_start", "record_timing", "pitch_44k", "karplus_level", "type_costs", "late_load_start", "late_take", "freeze_hold",
                   "loop_region", "variation", "filter_sends", "reverb_hold", "reverb_moves"))
LEAVE_PLAYING = frozenset(("link_clock", "voice_preset", "transients_time", "setup_slot_length", "record_load", "reverb_transitions", "reverb_cost", "reverb_standard", "proof", "rejudge_soak", "take_save", "long_save", "restored", "save_latency",
                           "first_run", "each_set", "judge_each_set", "tour_stop", "cm3", "halo", "preset_reload",
                           "drops_by_event", "load_xruns", "lost_replies", "recorder_cost", "proof3", "proof4", "judge_proof4", "proof5", "proof6",
                           "restore", "save_take", "tier", "load_steps", "judge_load_steps", "socket_buffers",
                           "reloads", "judge_reloads", "soak_after_reload", "backups_and_restore", "judge_backups",
                           "pixels", "count_proof", "gated", "raw_loss", "unpaced", "recall_lateness", "hook_cost", "silent_voices", "socket_trace", "load_steps_proof", "load_gaps", "judge_load_gaps"))


# The steps that only read saved evidence and judge it again: run with no
# device, no preflight and no lock (rig.sh needs no host for them)
OFFLINE = frozenset(("judge_proof4", "judge_each_set", "judge_reloads", "judge_backups", "judge_load_steps", "rejudge_soak",
                     "judge_load_gaps"))


def run_step(rig, name, *arguments):
    """One step by name: a QUIET one with the tour and the patterns stopped
    and put back; a counted one between counting_on and counting_off."""
    kept = late.quiet_strata(rig) if name in QUIET else None
    try:
        if name not in COUNTED:
            return STEPS[name](rig, *arguments)
        try:
            section17.counting_on(rig)
            return STEPS[name](rig, *arguments)
        finally:
            section17.counting_off(rig)
    finally:
        if kept is not None:
            late.unquiet_strata(rig, kept)
