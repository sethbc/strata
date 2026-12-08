"""#1391 on the device: the engine gate (lib/engine_gate.lua) paces every
engine command, counts it and repairs a loss. These steps check it on a
norns: the rig's own in-band counts proven under the gate first
(count_proof), then the set loads and source switches with the gate on
(gated), the raw loss with its checks off at several refills (raw_loss),
the repairs with the window opened (unpaced) and a step's hit behind a
seven-voice recall (recall_lateness). Each step is a function of a Rig
(rig.py), registered in sections.STEPS. See
docs/notes/test-harness/device-rig.md (#1391's gate).
"""
from contextlib import ExitStack
import os
import re
import time

import judge
import norns

SECTION = "1391"
VOICES = 7


def parse_voices(reply, tag):
    """One side's voices (`<tag> source,type,running[,voice_synth] ...`),
    each a dict, or None when the line is not there."""
    found = re.findall(r"^%s (.*)$" % re.escape(tag), reply, re.M)
    if not found:
        return None
    keys = ("source", "type", "running", "voice_synth")
    rows = []
    for voice in found[-1].split():
        fields = voice.split(",")
        try:
            rows.append(dict(zip(keys, map(int, fields))) if len(fields) <= len(keys) else None)
        except ValueError:
            rows.append(None)
    return rows


BASELINE_S, AFTER_S = 4.0, 1.0


def bucket_gaps(before, after):
    """Each bucket's commands the gate counted less those the engine
    took, between two reads of (the gate's counts, the engine's
    commandsTaken)."""
    return [round((after[0][i] - before[0][i]) - (after[1][i] - before[1][i])) for i in range(len(after[0]))]


def unseen_voices(gaps, mismatches):
    """The voices (1-7) the engine holds otherwise than Lua although none
    of their own commands was lost. Counts alone miss these differences."""
    return sorted({m["voice"] for m in mismatches if m["voice"] is not None and not gaps[m["voice"] - 1]})


def hit_lateness(times, mark, period, baseline_s=BASELINE_S, after_s=AFTER_S):
    """Phase relative to the baseline grid. Arrivals carry no originating step ordinal."""
    before = sorted(t for t in times if mark - baseline_s <= t < mark)
    if len(before) < 4:
        return None

    def offset(t, reference):
        value = (t - reference) % period
        return value - period if value > period / 2 else value
    offsets = sorted(offset(t, before[0]) for t in before)
    reference = before[0] + offsets[len(offsets) // 2]
    spread = max(abs(offset(t, reference)) for t in before)
    phases = [round(offset(t, reference), 4) for t in sorted(times) if mark <= t < mark + after_s]
    return {"baseline_hits": len(before), "baseline_spread_s": round(spread, 4), "hits_after": len(phases),
            "phase_offsets_s": phases, "max_abs_phase_s": max(map(abs, phases), default=None)}


def voice_mismatches(reads, count=judge.GATE_SETTLED_READS):
    complete, wrong = judge.gate_voice_readings(reads, count)
    if not complete:
        wrong.append({"voice": None, "field": "no read", "lua": None, "engine": None})
    return wrong


def parse_hits(reply):
    """sclang's hits (SC_HITS_READ's lines): [(name, time), ...]."""
    out = []
    for line in reply.splitlines():
        if line.startswith("rig-hits "):
            for item in line[len("rig-hits "):].split():
                name, at = item.rsplit(":", 1)
                out.append((name, float(at)))
    return out


# ------------------------------------------------------------ on the device
GATE = "rig.state().lib.engine_gate"
# each side's voices: Lua's source and type (0-based, as sent) and whether
# it runs; the engine's grainSource, type, grain synth and voice synth
LUA_VOICES = ('local S = rig.state(); local t = {}; for v = 1, %d do local voice = S.voices[v]; '
              't[#t + 1] = (voice.source - 1) .. "," .. (S.lib.types.of(v).index - 1) .. "," .. '
              '(voice.active and 1 or 0) end; print("rig-voices-lua " .. table.concat(t, " "))' % VOICES)
SC_VOICES = ('var e = Crone.engine; postln("rig-voices-sc " ++ (0..%d).collect({ arg v; [e.grainSource[v], '
             'e.areaState[\\voices][\\types][v], e.synths[e.grainKey(v)].notNil.binaryValue, '
             'e.synths[e.voiceKey(v)].notNil.binaryValue].join(",") }).join(" "))' % (VOICES - 1))
SETTLE_S = 8.0  # as section17's: the check (1 s after) answered and any repair sent
REPAIR_S = 3.0  # "the engine's voices equal to Lua's 3 s after" (the issue's last comment)
UNPACED_WINDOW = judge.OPEN_GATE_WINDOW  # bucket capacity and refill for the open controls
GATE_WINDOW_S = 0.02  # ENGINE_GATE.window_seconds
SOURCES_AT_ONCE = (2, 12, 1)  # all seven voices' source in one chunk, each in turn (buffer 1, voice 2's ring, synth)
REFILLS = "30,40,50"


def gate_settings(rig, window=None, checks=None, refill=None):
    """Apply the supplied settings and read back the burst, refill and
    checks. The legacy open-window argument opens both bucket limits."""
    if window == UNPACED_WINDOW and refill is None:
        refill = UNPACED_WINDOW
    text = ('local settings = %s.settings; assert(type(settings.refill_per_window) == "number", '
            '"gate refill unavailable"); ' % GATE)
    if window is not None:
        text += "settings.commands_per_window = %d; " % int(window)
    if refill is not None:
        text += "settings.refill_per_window = %d; " % int(refill)
    if checks is not None:
        text += "settings.checks = %s; " % ("true" if checks else "false")
    reply = rig.device.lua(text + 'print("rig-gate " .. settings.commands_per_window .. " " .. '
                           'settings.refill_per_window .. " " .. tostring(settings.checks))',
                           wait=3, until="rig-gate")
    found = re.findall(r"^rig-gate (\d+) (\d+) (true|false)\s*$", reply, re.M)
    if not found:
        raise norns.RigError("no rig-gate line with burst, refill and checks: %r" % reply[-200:])
    window_found, refill_found, checks_found = found[-1]
    if window == refill == UNPACED_WINDOW:
        # A larger capacity alone leaves the old token balance in place.
        # The next window replenishes it before the control sends its burst.
        time.sleep(GATE_WINDOW_S)
    return {"window": int(window_found), "refill": int(refill_found), "checks": checks_found == "true"}


def restore_gate_settings(rig, found):
    restored = gate_settings(rig, **found)
    if restored != found:
        raise norns.RigError("gate settings after put-back: %s, expected %s" % (restored, found))


def gate_trials(windows, refills, found_refill):
    """Requested burst/refill pairs. An omitted refill uses the one found
    before the sweep, except for the legacy open-window argument."""
    bursts = [int(value) for value in windows.split(",") if value]
    rates = [int(value) for value in refills.split(",") if value] if refills else []
    if not bursts or any(window <= 0 for window in bursts) or any(rate <= 0 for rate in rates):
        raise norns.RigError("give positive gate burst and refill settings")
    if not rates:
        return [(window, UNPACED_WINDOW if window == UNPACED_WINDOW else found_refill) for window in bursts]
    return [(window, refill) for window in bursts for refill in rates]


def repairs(rig):
    return int(float(rig.device.lua_value(GATE + ".repairs()")))


def wait_drained(rig, limit=30.0, observation=None, dispatch_before=None):
    """Poll for an empty queue. Record the possible drain interval on the host monotonic clock."""
    began = time.monotonic()
    lower = dispatch_before
    while time.monotonic() - began < limit:
        started = time.monotonic()
        empty = int(float(rig.device.lua_value(GATE + ".waiting()"))) == 0
        finished = time.monotonic()
        if empty:
            if observation is not None and lower is not None:
                observation.extend((lower, finished))
            break
        lower = started
        time.sleep(0.1)
    return round(time.monotonic() - began, 2)


def read_voices(rig, reads=3, gap=1.0):
    """[(lua, engine), ...]: both sides' voices, `reads` times `gap` apart."""
    out = []
    for index in range(reads):
        if index:
            time.sleep(gap)
        lua = parse_voices(rig.device.lua(LUA_VOICES, wait=3, until="rig-voices-lua"), "rig-voices-lua")
        engine = parse_voices(rig.device.sc(SC_VOICES, wait=3, until="rig-voices-sc"), "rig-voices-sc")
        out.append((lua, engine))
    return out


def counted_event(rig, label, action, repair_read=False):
    """One event with the in-band counts (section17's) zeroed before it:
    its commands by name, the gate's repairs during it, sclang's DF20
    rise, how long it took and how long the gate's queue took to drain,
    then both sides' voices compared (voice_mismatches), three reads a
    second apart after SETTLE_S; with `repair_read`, also timed reads on
    either side of the repair deadline."""
    import section17
    def read_df20():
        try:
            return section17.drops(rig).get("DF20")
        except (norns.RigError, ValueError) as error:
            rig.log("#1391 %s: DF20 unread (%s)" % (label, error))
            return None

    section17.zero_counts(rig)
    repairs_before = repairs(rig)
    df20_before = read_df20()
    began = time.monotonic()
    result = action()
    took = round(time.monotonic() - began, 2)
    drain = []
    dispatch_before = result.get("last_dispatch_after", began) if isinstance(result, dict) else began
    drained = wait_drained(rig, observation=drain, dispatch_before=dispatch_before)
    event = {"event": label, "seconds": took, "drained_s": drained, "result": result}
    settled = time.monotonic()
    if repair_read:
        event.update(drain_observed=drain, reads_3s=[], read_times_3s=[])
        earliest, latest = drain or (began, settled)
        for anchor in (earliest - 0.5, latest, latest + 0.5):
            time.sleep(max(0.0, anchor + REPAIR_S - time.monotonic()))
            started = time.monotonic()
            event["reads_3s"].extend(read_voices(rig, reads=1))
            event["read_times_3s"].append([started, time.monotonic()])
    time.sleep(max(0.0, SETTLE_S - (time.monotonic() - settled)))
    counts = section17.read_counts(rig) or {"lua_sent": None, "sclang_received": None}
    event.update(counts)
    event["names_lost"] = section17.names_lost(counts)
    event["repairs"] = repairs(rig) - repairs_before
    df20_after = read_df20()
    event["df20_rise"] = df20_after - df20_before if df20_before is not None and df20_after is not None else None
    reads = read_voices(rig)
    event["mismatches"] = voice_mismatches(reads)
    event["reads"] = [list(pair) for pair in reads]
    rig.log("#1391 %s: %s" % (label, judge.gate_event_text(event)))
    return event


def start_switch_voices(rig):
    rig.report('rig.mute_all(false); for v = 1, %d do params:set("v" .. v .. "_source", 1) end; rig.start_all(); '
               'rig.status()' % VOICES, "status")


def at_once_changes(rig, dispatch_times=None):
    completed = []
    for source in SOURCES_AT_ONCE:
        if dispatch_times is not None:
            dispatch_times.append(time.monotonic())
        reply = rig.device.lua('local n=0; for v=1,%d do local id="v"..v.."_source"; params:set(id,%d); '
                               'if params:get(id)==%d then n=n+1 end end; print("rig-at-once "..n)'
                               % (VOICES, source, source), wait=5, until="rig-at-once")
        if re.search(r"^rig-at-once 7\s*$", reply, re.M):
            completed.append(source)
        time.sleep(1.5)
    return completed


def all_at_once(rig):
    """All seven running on synths, then each of SOURCES_AT_ONCE to all seven in one chunk."""
    start_switch_voices(rig)
    time.sleep(2)
    return at_once_changes(rig)


def timed_fast_switches(rig, dispatch_times):
    """Bracket the final return to synth without interrupting the unchanged 70-switch clock."""
    import section7
    release = ('local run=rig.gate_switch_run; if run and not run.done and run.clock then '
               'clock.cancel(run.clock) end; rig.gate_switch_run=nil; ')
    try:
        dispatch_times.append(time.monotonic())
        start = (release + 'local current={done=false}; rig.gate_switch_run=current; '
                 + section7.switches_command('current.done=true; ')
                 + '; current.clock=rig.switches; print("rig-switch-clock-started")')
        reply = rig.device.lua(start, wait=3, until="rig-switch-clock-started")
        if "rig-switch-clock-started" not in reply.splitlines():
            return []
        # Poll near the last round, leaving the normal clock undisturbed for most of the workload.
        time.sleep(max(0.0, dispatch_times[0] + 63 * section7.SWITCH_INTERVAL_S - time.monotonic()))
        deadline = dispatch_times[0] + 20
        while time.monotonic() < deadline:
            started = time.monotonic()
            state = rig.device.lua_value("rig.gate_switch_run and rig.gate_switch_run.done")
            if state == "true":
                return [70]
            if state == "false":
                # The final seven sends and the completion flag occupy one Lua callback.
                dispatch_times.append(started)
            time.sleep(.2)
        return []
    finally:
        rig.device.lua(release + 'print("rig-switch-clock-closed")', wait=2, until="rig-switch-clock-closed")


def switch_workload(rig, fast, repair_read=False):
    import section7
    start_switch_voices(rig)
    time.sleep(3 if fast else 2)
    dispatch_times = []
    try:
        reply = rig.device.sc(section7.source_watch(include_nodes=True), wait=3, until="rig-source-watch-on")
        if "rig-source-watch-on" not in reply.splitlines():
            return {"watch_armed": False}
        start_voices = read_voices(rig, reads=1)
        if fast and repair_read:
            completed = timed_fast_switches(rig, dispatch_times)
        elif fast:
            reply = rig.device.lua(section7.SWITCHES, wait=20, until="rig: switches done")
            completed = [70] if "rig: switches done" in reply.splitlines() else []
        else:
            completed = at_once_changes(rig, dispatch_times)
        time.sleep(.1)  # allow the 50 ms observer to see the final synth source
        reply = rig.device.sc(section7.SOURCE_READ, wait=3, until="rig-source-history-end")
        history = section7.source_changes(reply, include_nodes=True) if "rig-source-history-end" in reply.splitlines() else {}
        result = dict(watch_armed=True, start_voices=start_voices, completed=completed, source_history=history)
        if dispatch_times:
            result["last_dispatch_after"] = dispatch_times[-1]
        return result
    finally:
        norns.sc_confirmed(rig.device, section7.SOURCE_OFF, "rig-source-off",
                           "the source watch's removal (section7.SOURCE_OFF)", wait=3)


def factory_workload(rig, key):
    import section17
    norns.require_window(rig, "a set load (%s)" % key, norns.WINDOW_SET_LOAD)
    expected = section17.first_scene_name(rig, key)
    text = ('local f=rig.state().lib.factory; local ok=f.load("%s"); print("rig-load-accepted "..tostring(ok)); '
            'clock.run(function() for i=1,360 do if not f.loading() then break end; clock.sleep(.5) end; '
            'print("rig-load-end "..tostring(not f.loading())) end)' % key)
    reply = rig.device.lua(text, wait=185, until="rig-load-end")
    return dict(accepted=bool(re.search(r"^rig-load-accepted true\s*$", reply, re.M)),
                completed=bool(re.search(r"^rig-load-end true\s*$", reply, re.M)),
                loaded_sets=judge.loaded_sets(reply.splitlines()), first_scene=expected, scene=rig.scene())


def events_run(rig, labels, repair_read=False):
    """Each of `labels` (judge.GATE_EVENTS' names) as a counted event."""
    import late
    import section17
    out = []
    for label in labels:
        if label.startswith("set load ("):
            key = label[len("set load ("):-1]
            out.append(counted_event(rig, label, lambda: factory_workload(rig, key), repair_read))
        elif label == "fast source switches":
            late.quiet_strata(rig)
            out.append(counted_event(rig, label, lambda: switch_workload(rig, True, repair_read), repair_read))
        elif label == "all seven at once":
            late.quiet_strata(rig)
            out.append(counted_event(rig, label, lambda: switch_workload(rig, False, repair_read), repair_read))
        else:
            raise norns.RigError("no event %s (events: %s)" % (label, ", ".join(judge.GATE_EVENTS)))
        rig.report("rig.stop_all(); rig.status()", "status")
    return out


def with_counting(rig, body):
    """body(the gate's settings found) with the in-band counts on, the
    gate's settings put back as found after, whatever happens."""
    import section17
    found = gate_settings(rig)
    try:
        section17.install_counters(rig)
        return body(found)
    finally:
        try:
            restore_gate_settings(rig, found)
            # a loss with the checks off is repaired at the next check (one
            # counted command starts one): here, not in the next step's events
            before = repairs(rig)
            burst(rig, 1)
            time.sleep(REPAIR_S)
            rig.log("#1391: %d repairs at the put-back" % (repairs(rig) - before))
        finally:
            section17.counting_off(rig)


def burst(rig, n):
    """`n` setMasterDrift at the drift's own value, in one chunk."""
    rig.device.lua('local v = params:get("drift_amount"); for i = 1, %d do engine.setMasterDrift(v) end; '
                   'print("rig-burst")' % int(n), wait=10, until="rig-burst")


def gate_sum(rig):
    return float(rig.device.lua_value('(function() local s = 0 for _, c in ipairs(%s.counts()) do s = s + c end '
                                      'return s end)()' % GATE))


def count_proof(rig, paced="600", lossy="6000"):
    """The rig's in-band counts proven under the gate: a paced burst of
    `paced` setMasterDrift (the drift at its own value) counted by name on
    both sides; then `lossy` of them with the window opened and the checks
    off, the in-band loss against the gate's counts less the engine's own
    (commandsTaken) and sclang's DF20 rise (judge.count_proof)."""
    import section17
    rig.report("rig.stop_all(); rig.status()", "status")
    time.sleep(3)

    def body(found):
        out = {}
        section17.zero_counts(rig)
        burst(rig, paced)
        wait_drained(rig)
        time.sleep(4)
        out["paced"] = {"command": "setMasterDrift", "n": int(paced), "settings": found,
                        "counts": section17.read_counts(rig)}
        settings = gate_settings(rig, window=UNPACED_WINDOW, checks=False)
        time.sleep(2)
        section17.zero_counts(rig)
        lua_before, engine_before = gate_sum(rig), float(rig.device.sc_value("Crone.engine.commandsTaken.sum"))
        df20_before = section17.drops(rig).get("DF20")
        burst(rig, lossy)
        time.sleep(5)
        counts = section17.read_counts(rig)
        lua_after, engine_after = gate_sum(rig), float(rig.device.sc_value("Crone.engine.commandsTaken.sum"))
        out["unpaced"] = {"command": "setMasterDrift", "n": int(lossy), "settings": settings, "counts": counts,
                          "gate_lost": int((lua_after - lua_before) - (engine_after - engine_before)),
                          "df20_rise": section17.drops(rig).get("DF20") - df20_before}
        return out
    before = repairs(rig)
    out = with_counting(rig, body)  # its put-back repairs the lossy burst's global difference
    out["repairs_after_put_back"] = repairs(rig) - before
    rig.save_json(SECTION, "count-proof", dict(out, engine_broken=rig.engine_broken))
    rig.log("#1391 count proof: %s" % judge.count_proof(out)[1])
    return judgment(rig, live=("step count_proof", "1391/count-proof.json"))


def gated(rig, events=",".join(judge.GATE_EVENTS)):
    """judge.GATE_EVENTS with the gate and its checks at the load's
    settings (each load starts from ENGINE_GATE): the cuts and tide loads,
    7.3's 70 fast source switches and all seven voices at once; each
    counted, its repairs and the engine's voices against Lua's."""
    labels = [label for label in events.split(",") if label]
    if any(label.startswith("set load (") for label in labels):
        norns.require_window(rig, "gated")
    rig.listen(SECTION)
    try:
        out = with_counting(rig, lambda found: {"settings": found, "events": events_run(rig, labels)})
    finally:
        rig.quiet()
    rig.save_json(SECTION, "gated", dict(out, engine_broken=rig.engine_broken))
    return judgment(rig, live=("step gated", "1391/gated.json"))


def raw_loss(rig, windows=None, refills=None):
    """The cuts load and the 70 switches counted with checks off. By
    default, sweep refills at a fixed burst. A burst list alone still
    sweeps that list at the device's existing refill."""
    norns.require_window(rig, "raw_loss")
    if windows is None:
        windows, refills = str(judge.GATE_WINDOW), REFILLS if refills is None else refills
    out = {"windows": []}

    def body(found):
        for window, refill in gate_trials(windows, refills, found["refill"]):
            settings = gate_settings(rig, window=window, refill=refill, checks=False)
            out["windows"].append({"window": settings["window"], "settings": settings,
                                   "events": events_run(rig, ["set load (cuts)", "fast source switches"])})
        return out
    with_counting(rig, body)
    rig.save_json(SECTION, "raw-loss", out)
    return judgment(rig, live=("step raw_loss", "1391/raw-loss.json"))


def unpaced(rig):
    """The repairs: the window opened (UNPACED_WINDOW) with the checks on;
    the cuts load, the 70 switches and all seven at once, each read
    around REPAIR_S after the queue drained and again after SETTLE_S."""
    norns.require_window(rig, "unpaced")
    def body(found):
        settings = gate_settings(rig, window=UNPACED_WINDOW, checks=True)
        return {"settings": settings, "found": found,
                "events": events_run(rig, ["set load (cuts)", "fast source switches", "all seven at once"],
                                     repair_read=True)}
    rig.listen(SECTION)
    try:
        out = with_counting(rig, body)
    finally:
        rig.quiet()
    rig.save_json(SECTION, "unpaced", dict(out, engine_broken=rig.engine_broken))
    return judgment(rig, live=("step unpaced", "1391/unpaced.json"))


# a step's hits as sclang receives them: each retrigger and voiceOn, and the
# rig's mark, with sclang's time, at most HITS_HELD
HITS_HELD = 4000
SC_HITS_ON = ('~rigHits = List.new(%d); ~rigHitFunc = ~rigHitFunc ?? { { arg msg; var path = msg[0]; '
              'if ([\'/command/retrigger\', \'/command/voiceOn\', \'/rig/mark\'].includes(path) '
              'and: { ~rigHits.size < %d }) { ~rigHits.add([path, Main.elapsedTime]) } } }; '
              'thisProcess.removeOSCRecvFunc(~rigHitFunc); thisProcess.addOSCRecvFunc(~rigHitFunc); '
              'postln("rig-hits on")' % (HITS_HELD, HITS_HELD))
SC_HITS_OFF = 'thisProcess.removeOSCRecvFunc(~rigHitFunc); ~rigHitFunc = nil; ~rigHits = nil; postln("rig-hits off")'
SC_HITS_READ = ('~rigHits.clump(100).do({ arg part; postln("rig-hits " ++ part.collect({ arg hit; '
                'hit[0].asString.split($/).last ++ ":" ++ hit[1].round(0.0001) }).join(" ")) }); '
                'postln("rig-hits-end " ++ ~rigHits.size)')
BPM, DIVISION, DIVISION_BEATS = 120, 5, 0.5  # 1/8 (the sequencer's division 5): a period long enough to read a late hit
LATENESS_STEPS = 16  # every step of each voice's pattern (PATTERN_LENGTH)
LATENESS_SETUP = ('params:set("clock_tempo", %d); params:set("scene_sequencer_enabled", 0); '
                  'for v = 1, %d do params:set("v" .. v .. "_source", 1); params:set("v" .. v .. "_seq_length", 16); '
                  'params:set("v" .. v .. "_seq_division", %d); params:set("v" .. v .. "_seq_swing", 50); '
                  'for s = 1, 16 do rig.state().lib.sequencer.set_level(v, s, 10) end end; '
                  'if not rig.state().pattern_playing then pattern_toggle() end; rig.status()')
LATENESS_STOP = 'if rig.state().pattern_playing then pattern_toggle() end; rig.stop_all(); rig.status()'
# What the step changes, kept in matron's global rig_kept1391 before it and
# put back after it on every exit path (as section 4's rig_kept4): the
# globals and each voice's params the setup and the bursts set, every
# step's level of all seven voices, and whether the patterns played
LATENESS_GLOBALS = ("clock_tempo", "scene_sequencer_enabled")
LATENESS_VOICE_KEYS = ("source", "seq_length", "seq_division", "seq_swing")
LATENESS_KEEP = ('local S = rig.state(); rig_kept1391 = {params = {}, levels = {}, active = {}, playing = S.pattern_playing and true '
                 'or false}; local ids = {%s}; for v = 1, %d do for _, key in ipairs({%s}) do '
                 'ids[#ids + 1] = "v" .. v .. "_" .. key end end; '
                 'for _, id in ipairs(ids) do rig_kept1391.params[id] = params:get(id) end; '
                 'for v = 1, %d do rig_kept1391.active[v] = S.voices[v].active; rig_kept1391.levels[v] = {}; for s = 1, %d do '
                 'rig_kept1391.levels[v][s] = S.patterns[v][s] end end; print("rig-kept1391 " .. #ids)')
# the patterns stopped if they were not playing, the levels, the sources
# before the other params (sorted), then the patterns started again if
# they were playing. Keep the snapshot until the comparison has verified the put-back.
LATENESS_PUT_BACK = ('local k, n = rig_kept1391, 0; if k then local S = rig.state(); '
                     'if S.pattern_playing and not k.playing then pattern_toggle() end; '
                     'for v, levels in pairs(k.levels) do for s, level in pairs(levels) do '
                     'S.lib.sequencer.set_level(v, s, level) end end; '
                     'local ids = {}; for id in pairs(k.params) do ids[#ids + 1] = id end; '
                     'table.sort(ids, function(a, b) local ra, rb = a:match("_source$") and 0 or 1, '
                     'b:match("_source$") and 0 or 1; if ra ~= rb then return ra < rb end; return a < b end); '
                     'for _, id in ipairs(ids) do params:set(id, k.params[id]) end; n = #ids; '
                     'if k.playing and not S.pattern_playing then pattern_toggle() end; '
                     'for v, active in ipairs(k.active or {}) do '
                     'if S.voices[v].active ~= active then toggle_voice(v) end end end; '
                     'print("rig-put1391 " .. n)')
LATENESS_FORGET = 'rig_kept1391 = nil; print("rig-forgot1391")'



def lateness_keep():
    """LATENESS_KEEP's chunk for this script's voices and steps."""
    return LATENESS_KEEP % (", ".join('"%s"' % g for g in LATENESS_GLOBALS), VOICES,
                            ", ".join('"%s"' % k for k in LATENESS_VOICE_KEYS), VOICES, LATENESS_STEPS)


# A line of key=value pairs from the live script or the kept snapshot.
LATENESS_STATE = ('local S, k, parts = rig.state(), %s, {}; '
                  'if %s and not k then print("rig-state1391 none"); return end; '
                  'local function value(id) if k then return k.params[id] end; return params:get(id) end; '
                  'local patterns, playing = S.patterns, S.pattern_playing; '
                  'if k then patterns, playing = k.levels, k.playing end; '
                  'for _, id in ipairs({%s}) do parts[#parts + 1] = id .. "=" .. tostring(value(id)) end; '
                  'parts[#parts + 1] = "playing=" .. tostring(playing and true or false); '
                  'for v = 1, %d do local active; if k then if k.active then active = k.active[v] end '
                  'else active = S.voices[v].active end; parts[#parts + 1] = "v" .. v .. "_active=" .. tostring(active); '
                  'for _, key in ipairs({%s}) do local id = "v" .. v .. "_" .. key; '
                  'parts[#parts + 1] = id .. "=" .. tostring(value(id)) end; local levels = {}; '
                  'for s = 1, %d do levels[s] = tostring(patterns[v][s]) end; '
                  'parts[#parts + 1] = "v" .. v .. "_levels=" .. table.concat(levels, ",") end; '
                  'print("rig-state1391 " .. table.concat(parts, " "))')


def lateness_state(kept=False):
    """LATENESS_STATE's chunk for either view of the script."""
    return LATENESS_STATE % ("rig_kept1391" if kept else "nil", "true" if kept else "false",
                             ", ".join('"%s"' % g for g in LATENESS_GLOBALS), VOICES,
                             ", ".join('"%s"' % k for k in LATENESS_VOICE_KEYS), LATENESS_STEPS)


def parse_state(line):
    """A rig-state1391 line as {key: value text}."""
    return dict(part.split("=", 1) for part in line.split("rig-state1391 ", 1)[1].split() if "=" in part)


def state_differences(before, after):
    """The changed or unread fields in a complete comparison."""
    fields = (*LATENESS_GLOBALS, "playing", *("v%d_%s" % (voice, key) for voice in range(1, VOICES + 1)
                                             for key in (*LATENESS_VOICE_KEYS, "levels", "active")))

    def read_value(state, key):
        value = state.get(key)
        if key == "playing" or key.endswith("_active"):
            return value if value in ("true", "false") else None
        readings = value.split(",") if value else []
        length = LATENESS_STEPS if key.endswith("_levels") else 1
        if len(readings) == length and all(reading and reading != "nil" for reading in readings):
            return value
        return None

    differences = []
    for key in sorted(fields):
        old, new = read_value(before, key), read_value(after, key)
        if old is None or new is None or old != new:
            differences.append("%s: %s before, %s after" % (key, old or "not read", new or "not read"))
    return differences


def read_state(rig, kept=False):
    found = [line for line in rig.device.lua(lateness_state(kept), wait=5, until="rig-state1391 ").splitlines()
             if line.startswith("rig-state1391 ")]
    if kept and found and found[-1] == "rig-state1391 none":
        return None  # explicit absence of a snapshot
    return parse_state(found[-1]) if found else {}


def restore_lateness(rig, before):
    """Put back the kept state and discard it only after a complete match."""
    rig.device.lua(LATENESS_PUT_BACK, wait=10, until="rig-put1391 ")
    after = read_state(rig)
    differences = state_differences(before, after)
    if not differences:
        rig.device.lua(LATENESS_FORGET, wait=5, until="rig-forgot1391")
    return {"before": before, "after": after, "differences": differences, "verified": not differences}


# a burst sent at a phase of the step period (a sync to the division,
# then a sleep): the sequencer's steps keep their own anchor, so no sync
# lands a burst just before a step, and the bursts' phases cover the period
# instead (burst_phases); the mark just before each burst
BURST_AT_PHASE = ('clock.run(function() clock.sync(%s); clock.sleep(%s); osc.send_crone("/rig/mark"); '
                  'for v = 1, %d do params:set("v" .. v .. "_source", %d) end; print("rig-at-once") end)')


def burst_phases(period, bursts):
    """The sleeps after the sync of `bursts` bursts, spread evenly over
    one step period."""
    return [round(period * index / bursts, 4) for index in range(bursts)]


def recall_lateness(rig, bursts="8"):
    """A step's hit behind a seven-voice recall at BPM: all seven voices
    playing every step at 1/8 on their synths, then (`bursts` times) all
    seven voices' sources switched in one chunk, the discrete switches of
    a recall that switches them, at phases spread over a step
    (burst_phases), with a mark sent through the crone address just
    before; each hit's arrival in sclang against the grid of
    the hits before the mark (hit_lateness). The switch stands in for a
    scene recall: what a recall sends beside it (its continuous values)
    is not in the burst."""
    period = DIVISION_BEATS * 60.0 / BPM
    out = {"bpm": BPM, "period_s": period, "bursts": []}

    def body(found):
        # Verify a killed run's put-back against its kept state before the next snapshot can replace it.
        kept = read_state(rig, kept=True)
        if kept is not None:
            if state_differences(kept, kept):
                raise norns.RigError("#1391 prior snapshot incomplete; retained for recovery")
            recovered = restore_lateness(rig, kept)
            if not recovered["verified"]:
                raise norns.RigError("#1391 prior put-back unverified: " + "; ".join(recovered["differences"]))
        before = read_state(rig)
        if state_differences(before, before):
            raise norns.RigError("#1391 lateness: incomplete initial state")
        reply = rig.device.lua(lateness_keep(), wait=5, until="rig-kept1391 ")
        if not any(line.startswith("rig-kept1391 ") for line in reply.splitlines()):
            raise norns.RigError("#1391 lateness: the keep was not confirmed")
        kept = read_state(rig, kept=True)
        if not kept or state_differences(kept, kept):
            raise norns.RigError("#1391 lateness: saved state unread; retained for recovery")
        before = kept
        try:
            rig.device.sc(SC_HITS_ON, wait=3, until="rig-hits on")
            try:
                rig.report(LATENESS_SETUP % (BPM, VOICES, DIVISION), "status")
                time.sleep(6)
                for index, sleep in enumerate(burst_phases(period, int(bursts))):
                    rig.device.lua(BURST_AT_PHASE % (DIVISION_BEATS, sleep, VOICES, SOURCES_AT_ONCE[index % 2]),
                                   wait=5, until="rig-at-once")
                    time.sleep(5)
                hits = parse_hits(rig.device.sc(SC_HITS_READ, wait=10, until="rig-hits-end"))
            finally:
                try:
                    norns.sc_confirmed(rig.device, SC_HITS_OFF, "rig-hits off",
                                       "the hits' removal (section1391.SC_HITS_OFF)", wait=3)
                finally:
                    rig.report(LATENESS_STOP, "status")
        finally:
            # the script as found: tempo, the scene sequencer, each voice's source, length, division and swing,
            # every step's level, the patterns playing or not; then read again against the reading before
            result = restore_lateness(rig, before)
            out["put_back"] = result
            if result["verified"]:
                rig.log("#1391 lateness put-back: the script as found (%d values)" % len(before))
            else:
                rig.log("#1391 lateness put-back unverified: " + "; ".join(result["differences"]))
        marks = [t for name, t in hits if name == "mark"]
        times = [t for name, t in hits if name != "mark"]
        out["bursts"] = [dict(hit_lateness(times, mark, period) or {"grid": None}, mark=mark,
                              around=[round(t - mark, 4) for t in times if abs(t - mark) < period * 2.5])
                         for mark in marks]
        out["hits"] = len(times)
        return out
    with_counting(rig, body)
    phases = [b.get("max_abs_phase_s") for b in out["bursts"]]
    out["measurement"] = "arrival_phase"
    out["text"] = ("at %d BPM, 1/8 steps: maximum absolute arrival phase offset per burst %s ms; "
                   "whole-step delay and missing hits are ambiguous without originating step IDs"
                   % (BPM, [round(x * 1000, 1) if x is not None else None for x in phases]))
    if not out["put_back"]["verified"]:
        out["text"] += "; script put-back unverified"
    rig.save_json(SECTION, "lateness", out)
    rig.log("#1391 lateness: %s" % out["text"])
    return judgment(rig, live=("step recall_lateness", "1391/lateness.json"))


def switches_loss(rig, hooks):
    """One run of 7.3's 70 switches (all seven voices on their synths,
    the tour and patterns off), its loss by the gate's counts less the
    engine's own (no hook needed), sclang's DF20 rise and the gate's
    repairs; with `hooks`, the rig's in-band counts on through it."""
    import section17
    import section7
    with ExitStack() as cleanup:
        if hooks:
            cleanup.callback(section17.counting_off, rig)
            section17.install_counters(rig)
        cleanup.callback(rig.report, "rig.stop_all(); rig.status()", "status")
        rig.report('params:set("scene_sequencer_enabled", 0); if rig.state().pattern_playing then pattern_toggle() end; '
                   'rig.stop_all(); rig.mute_all(false); for v = 1, %d do params:set("v" .. v .. "_source", 1) end; '
                   'rig.start_all(); rig.status()' % VOICES, "status")
        time.sleep(3)
        if hooks:
            section17.zero_counts(rig)
        lua, engine = gate_sum(rig), float(rig.device.sc_value("Crone.engine.commandsTaken.sum"))
        df20, before = section17.drops(rig)["DF20"], repairs(rig)
        rig.device.lua(section7.SWITCHES, wait=20, until="rig: switches done")
        wait_drained(rig)
        time.sleep(1)
        lua2, engine2 = gate_sum(rig), float(rig.device.sc_value("Crone.engine.commandsTaken.sum"))
        df20_2 = section17.drops(rig)["DF20"]
        time.sleep(REPAIR_S + 3)
        run = {"hooks": hooks, "sent": int(lua2 - lua), "engine_lost": int((lua2 - lua) - (engine2 - engine)),
               "df20_rise": df20_2 - df20, "repairs": repairs(rig) - before}
        if hooks:
            run["counts"] = section17.read_counts(rig)
        return run


def hook_cost(rig, trials="6"):
    """What the rig's own counting hooks cost: 7.3's switches `trials`
    times without the hooks and as often with them, alternating, each
    run's loss read by the gate's counts less the engine's (which need no
    hook). The engine's count is read a moment after Lua's, so a few
    commands sent between the reads read as a small negative or positive
    loss. Told in #1391's row, not judged."""
    runs = []
    for _ in range(int(trials)):
        for hooks in (False, True):
            runs.append(switches_loss(rig, hooks))
            rig.log("#1391 hook cost: %s" % runs[-1])
    out = {"runs": runs}
    for hooks in (False, True):
        losses = [r["df20_rise"] for r in runs if r["hooks"] == hooks]
        out["with" if hooks else "without"] = {"df20_rises": losses, "lossy_runs": sum(1 for x in losses if x),
                                               "mean_df20_rise": round(sum(losses) / float(len(losses)), 1)}
    rig.save_json(SECTION, "hook-cost", out)
    rig.log("#1391 hook cost: without the hooks %s, with them %s" % (out["without"], out["with"]))
    return 0


def bucket_counts(rig):
    """(the gate's counts, the engine's commandsTaken), bucket by bucket."""
    lua = rig.device.lua('print("rig-buckets " .. table.concat(%s.counts(), ","))' % GATE, wait=3,
                         until="rig-buckets")
    sc = rig.device.sc('postln("rig-buckets " ++ Crone.engine.commandsTaken.join(","))', wait=3, until="rig-buckets")
    found = [re.findall(r"rig-buckets ([\d.,e+-]+)", reply) for reply in (lua, sc)]
    if not found[0] or not found[1]:
        raise norns.RigError("no rig-buckets line")
    return tuple([float(x) for x in f[-1].split(",")] for f in found)


def silent_voices(rig, trials="5", window=str(UNPACED_WINDOW)):
    """Probe silent voices after `trials` source switches, with the checks
    on and the gate's window at `window` (the window opened by default):
    every voice stopped, then all_at_once, the queue drained, SETTLE_S;
    then each bucket's commands the gate counted less those the engine
    took (repairs included) and the engine's voices against Lua's; a voice
    differing whose bucket lost nothing is unseen (unseen_voices)."""
    out = {"window": int(window), "trials": []}

    def body(found):
        out["settings"] = gate_settings(rig, window=int(window), checks=True)
        for _ in range(int(trials)):
            rig.report("rig.stop_all(); rig.status()", "status")
            time.sleep(1)
            before, repairs_before = bucket_counts(rig), repairs(rig)
            all_at_once(rig)
            wait_drained(rig)
            time.sleep(SETTLE_S)
            gaps = bucket_gaps(before, bucket_counts(rig))
            reads = read_voices(rig)
            wrong = voice_mismatches(reads)
            trial = {"gaps": gaps, "repairs": repairs(rig) - repairs_before, "mismatches": wrong,
                     "unseen": unseen_voices(gaps, wrong), "reads": reads}
            out["trials"].append(trial)
            rig.log("#1391 silent voices: gaps %s, %d repairs, unseen %s" % (gaps, trial["repairs"], trial["unseen"]))
        rig.report("rig.stop_all(); rig.status()", "status")
        return out
    with_counting(rig, body)
    rig.save_json(SECTION, "silent-voices", dict(out, engine_broken=rig.engine_broken))
    return judgment(rig, live=("step silent_voices", "1391/silent-voices.json"))


def gate_evidence(rig, names, runs):
    """Latest file for each step overall and at each recorded device commit.
    The current file comes first. Archives use the recorded run date and
    saved stamp, which survive a copy of the evidence tree."""
    from rig import kept_versions

    latest, by_commit, order = {}, {}, {}
    for name in names:
        path = os.path.join(SECTION, name + ".json")
        base, suffix = os.path.splitext(path)
        order[path] = (runs.get(path, {}).get("date") or "", True, "", 0)
        archives = []
        for _, archived in kept_versions(rig.out, path):
            day, time_of_day, *collision = archived[len(base) + 1:-len(suffix)].split("-")
            order[archived] = (runs.get(archived, {}).get("date") or "", False, day + "-" + time_of_day,
                               int(collision[0]) if collision else 1)
            archives.append(archived)
        for relative in [path] + sorted(archives, key=order.__getitem__, reverse=True):
            if not os.path.isfile(os.path.join(rig.out, relative)):
                continue
            latest.setdefault(name, relative)
            commit = runs.get(relative, {}).get("commit")
            if commit:
                by_commit.setdefault(commit, {}).setdefault(name, relative)
    return latest, by_commit, order


def historical_gate_graph(rig, entry, paths, runs):
    """Match an older verdict's graph to its entire original pool unless
    that verdict already identified the individual capture that saw it."""
    import rejudge
    from landing10 import historical_paths

    if not entry or (entry.get("commit") and entry["commit"] != rig.run_of("", paths)["commit"]):
        return {}
    if not entry.get("evidence_ids") and entry.get("commit") and entry.get("date"):
        # run_of dates a pool by its latest input. Include older members
        # on the same commit, including ledger entries omitted in a copy.
        by_date = {}
        for path, run in runs.items():
            date = run.get("date")
            if path.startswith(SECTION + "/") and run.get("commit") == entry["commit"] and date and date <= entry["date"]:
                by_date.setdefault(date, {})[path] = run
        choices = {}
        for path in entry["evidence"].split(", "):
            choices[path] = [match for date, ledger in by_date.items()
                             for match in historical_paths(ledger, path, dict(entry, date=date))]
        latest = [path for path, options in choices.items()
                  if any(runs[name]["date"] == entry["date"] for name in options)]
        if len(latest) == 1:
            # Only this member can account for the recorded date of the verdict.
            path = latest[0]
            choices[path] = [name for name in choices[path] if runs[name]["date"] == entry["date"]]
        cited = []
        for path, matches in choices.items():
            if len(matches) > 1 and set(matches).intersection(paths):
                rig.log("rejudge #1391: indistinguishable historical captures of " + path)
                return None
            cited.append(matches[0] if len(matches) == 1 else path)
        entry = dict(entry, evidence=", ".join(cited))
    return rejudge.capture_observations(rig, entry, paths, pooled=True)


def judgment(rig, report_dependencies=False, live=None):
    """Choose the newest decisive measurement from one device commit.
    Pending trials leave an earlier measured result in place. `live`: (the
    step, the file it measured); the verdict replaces a hand override only
    when it is judged on that file (one of the governing files it rests
    on), never after a step whose file is told, not judged (#1800)."""
    import rejudge
    if live:
        rig = rejudge.KeepOverrides(rig, live[0], measured=live[1])
    core = ("count-proof", "gated", "unpaced")
    governing = core + ("silent-voices",)
    diagnostic = ("raw-loss", "lateness", "silent-voices", "hook-cost")
    runs = rig.read_json("runs.json", {})
    previous = rig.read_json("verdicts.json", {}).get("#1391")
    if previous and not previous.get("evidence_ids"):
        # Old rows list the tell-only files as evidence but were dated from
        # the governing files. Use that same group for the legacy match.
        told = tuple(os.path.join(SECTION, name) for name in diagnostic if name not in governing)
        cited = [path.strip() for path in previous.get("evidence", "").split(",")]
        previous = dict(previous, evidence=", ".join(path for path in cited if not path.startswith(told)))
    # Raw files written before graph capture have only their original
    # verdict as a witness. Keep that binding when a different cohort wins.
    binding = (previous or {}).get("capture_ids", {}).get("historical_graph")
    observed = rejudge.carried(previous)
    if not binding and observed.get("engine_broken"):
        binding = {key: previous[key] for key in ("evidence", "evidence_ids", "probe_ids", "commit", "date")
                   if key in previous}
        binding["engine_broken"] = observed["engine_broken"]
    latest, by_commit, order = gate_evidence(rig, core + diagnostic, runs)

    def judge_saved(paths):
        data = {name: rig.read_json(path, None) for name, path in paths.items()}
        commits = {name: runs.get(paths[name], {}).get("commit") for name in core if name in paths}
        verdict, what = judge.gate_1391(data.get("count-proof"), data.get("gated"), data.get("unpaced"),
                                        raw=data.get("raw-loss"), lateness=data.get("lateness"),
                                        silent=data.get("silent-voices"), hooks=data.get("hook-cost"),
                                        evidence_commits=commits)
        if verdict == judge.FAILED and (len(set(commits.values())) != 1 or None in commits.values()):
            verdict = judge.NOT_YET
            what = "the confirmation needs one recorded device commit: " + ", ".join(
                "%s %s" % (name, commit or "unrecorded") for name, commit in commits.items())
        judged_from = [paths[name] for name in governing if name in paths]
        kept = rejudge.capture_observations(rig, previous, judged_from, pooled=True)
        graph = historical_gate_graph(rig, binding, judged_from, runs)
        ambiguous = graph is None or kept is None
        kept = {} if ambiguous else dict(kept, **graph)
        if not kept.get("engine_broken"):
            # A live preflight can belong to a different step or commit.
            # Only probes saved with the selected governing files apply.
            kept["engine_broken"] = None
            for name in governing:
                broken = (data.get(name) or {}).get("engine_broken")
                if broken:
                    kept["engine_broken"] = broken
                    identity = runs.get(paths[name], {})
                    probe_id = identity.get("file_id") or identity.get("capture")
                    if probe_id:
                        kept["probe_ids"] = [probe_id]
                    break
        if ambiguous and verdict != judge.FAILED and not kept["engine_broken"]:
            kept = None
        return verdict, what, judged_from, kept

    def core_trials_in_order(paths):
        return sorted((order[paths[name]] for name in core if name in paths), reverse=True)

    candidates = [paths for paths in by_commit.values() if any(name in paths for name in core)]
    selected = None
    for paths in sorted(candidates, key=core_trials_in_order, reverse=True):
        verdict, what, judged_from, kept = judge_saved(paths)
        row = paths, verdict, what, judged_from, kept
        if verdict != judge.NOT_YET or (kept and kept.get("engine_broken")):
            selected = row
            break
        if selected is None and all(name in paths for name in core):
            selected = row
    if selected is None:
        # No decisive or complete set. Report missing/mixed primary
        # evidence, but qualify a loss only against its own commit.
        paths = {name: latest[name] for name in core if name in latest}
        commits = {runs.get(path, {}).get("commit") for path in paths.values()}
        if len(commits) == 1 and None not in commits:
            paths = by_commit[next(iter(commits))]
        selected = paths, *judge_saved(paths)

    paths, verdict, what, judged_from, kept = selected
    if kept is None:
        return 0
    if report_dependencies:
        for name in diagnostic:
            if name in paths:
                rig.log("rejudge #1391: using " + paths[name])
            else:
                rig.log("rejudge #1391: no %s/%s.json for the selected measurement, so judged without it" %
                        (SECTION, name))
    files = [paths[name] for name in core + diagnostic if name in paths]
    rig.verdict("#1391", verdict, what, evidence=", ".join(files), judged_from=judged_from, kept=kept,
                capture_ids={"historical_graph": binding} if binding else None)
    return 0
