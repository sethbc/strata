"""#6 12.3. Time the slice editor's transients pass alongside a pattern and a Lua LFO."""

from bisect import bisect_left, bisect_right
from contextlib import contextmanager

import json
import math
import os
import re
import shlex
import statistics
import time

import consoles
import judge
import norns
from rig import SC_CLEAR_ONSET_OBSERVER
import section3
import section7
import section1388

SECTION = "12"
DURATIONS = (16, 300)
BPM = 180
HIT_PERIOD = 60 / BPM / 8  # voice 1, division 1 (one eighth of one beat)
WATCH_SECONDS = 90  # acquisition deadline; an incomplete pass has no measured duration


def number(n):
    return type(n) in (float, int) and math.isfinite(n)


def intervals(times, low, high, period=None):
    """Include the two flanking events: a complete stall must not become an empty, clean window."""
    if times[0] > low or times[-1] < high:
        return None
    previous = max(i for i, at in enumerate(times) if at <= low)
    following = next(i for i, at in enumerate(times) if at >= high)
    gaps = [times[i] - times[i - 1] for i in range(previous + 1, following + 1)]
    if not gaps:
        return None
    median = statistics.median(gaps)
    return dict(
        events=sum(low <= at < high for at in times),
        min_gap_s=min(gaps),
        max_gap_s=max(gaps),
        median_gap_s=median,
        missed_periods=sum(max(0, round(gap / period) - 1) for gap in gaps) if period is not None else None,
    )


def aligned_windows(data, marks, streams):
    """Compare both clocks across the run; SC_HITS_READ rounds its markers to 0.1 ms."""
    sent, bridges = data.get("sent"), data.get("bridges")
    if not isinstance(sent, list) or len(sent) != 4 or not all(map(number, sent)):
        return False
    if (
        not isinstance(bridges, list)
        or len(bridges) != 2
        or not all(isinstance(p, list) and len(p) == 3 and all(map(number, p)) and p[0] <= p[2] for p in bridges)
    ):
        return False
    if not (
        bridges[0][2] <= sent[0] <= data["began"] < data["ended"] <= sent[1] < sent[2] < sent[3] <= bridges[1][0]
        and bridges[0][1] < marks[0] < marks[3] < bridges[1][1]
    ):
        return False
    # Matron reads before and after each sclang clock sample bracket the
    # offset. The intersection also detects a discontinuity across the pass.
    rounding = 0.00005
    low = max(left - sc for left, sc, right in bridges) - rounding
    high = min(right - sc for left, sc, right in bridges) + rounding
    elapsed = data["ended"] - data["began"]
    if low > high or not all(low <= m - s <= high for m, s in zip(sent, marks)):
        return False
    # A received marker cannot predate its send. Even this tighter offset
    # must locate a common interior of the full pass on the sclang clock.
    low = max(low, max(m - s - rounding for m, s in zip(sent, marks)))
    if high - low >= elapsed or sent[3] + rounding < sent[2] + elapsed:
        return False

    # Measure only when EVERY possible placement of the full-duration window
    # selects the same events and flanking gaps as the observed markers.
    # The ordered event indexes can change only when a boundary crosses an
    # event, so the extremes prove all intermediate placements as well.
    for a, b, start in ((marks[0], marks[1], data["began"]), (marks[2], marks[3], sent[2])):
        # Offset cancels in a duration. Only the two markers' actual
        # rounding can account for a shorter span, including a sub-tick one.
        if b - a + 2 * rounding < elapsed:
            return False
        for boundary, observed in ((start, a), (start + elapsed, b)):
            left = min(boundary - high, observed - rounding)
            right = max(boundary - low, observed + rounding)
            if any(bisect_left(times, left) != bisect_right(times, right) for times in streams):
                return False
    return True


RECEIPT_LIMIT = 16384
EDGE_NAMES = ("analysis-start", "analysis-end", "reference-start", "reference-end")


def local_trace(data, elapsed):
    """Assign each command receipt to the editor’s Unix-time interval on the same Pi."""
    receipts, sent = data.get("receipts"), data.get("sent")
    start, end = data.get("reference_began"), data.get("reference_ended")
    if (data.get("clock_source") != "linux-realtime" or not isinstance(receipts, list)
            or type(data.get("receipt_count")) is not int or len(receipts) != data["receipt_count"]
            or not 1 <= len(receipts) < RECEIPT_LIMIT
            or not isinstance(sent, list) or len(sent) != 4 or not all(map(number, sent))
            or not number(start) or not number(end)
            or not sent[0] <= data["began"] < data["ended"] <= sent[1] < sent[2] <= start < end <= sent[3]
            or end < start + elapsed):
        return None
    edges = (data["began"], data["ended"], start, start + elapsed)
    # gettimeofday truncates matron’s sample to microseconds. Include that
    # tick and the representation of both epoch timestamps in comparisons.
    precision = 1e-6 + 2 * math.ulp(end)
    previous_wall = previous_sc = -math.inf
    offset_low, offset_high = -math.inf, math.inf
    markers, hits, updates = [], [], []
    for receipt in receipts:
        if not isinstance(receipt, list) or len(receipt) != 5 or not all(map(number, receipt[1:])):
            return None
        kind, left, sc, right, value = receipt
        if not previous_wall <= left <= right or sc <= previous_sc:
            return None
        previous_wall, previous_sc = right, sc
        # Read realtime immediately on either side of Main.elapsedTime. All
        # samples must allow a common offset throughout this particular run.
        offset_low = max(offset_low, left - sc - precision)
        offset_high = min(offset_high, right - sc + precision)
        if kind in EDGE_NAMES:
            markers.append((kind, left, right))
        elif kind in ("hit", "update"):
            # Even a single overlapping receipt makes its membership and
            # one of the flanking intervals uncertain. Withhold both windows.
            if any(left - precision <= edge <= right + precision for edge in edges):
                return None
            if kind == "hit":
                hits.append(sc)
            else:
                updates.append([sc, value])
        else:
            return None
    if offset_low > offset_high or tuple(row[0] for row in markers) != EDGE_NAMES:
        return None
    for i, (_, left, right) in enumerate(markers):
        if right + precision < sent[i] or (i < 3 and right + precision >= sent[i + 1]):
            return None
    # Every offset in this intersection assigns exactly the same musical
    # commands. The markers witness acquisition; OSC transit is outside
    # the editor clock. Gap lengths use the original Main.elapsedTime.
    offset = (offset_low + offset_high) / 2
    return [edge - offset for edge in edges], hits, updates


def drift_period(data, marks, updates):
    """Median interval of the independently observed complete, uninterrupted control cycles."""
    stimulus = data.get("drift_stimulus")
    if not isinstance(stimulus, dict) or stimulus.get("shape") != "up":
        return None
    # The exponential rate knob reads 1.0000000000000002 at its 1 Hz setting.
    settings = {"base": 0.05, "rate": 1, "depth": 50, "offset": 0, "tick_hz": 48}
    if any(
        not number(stimulus.get(key)) or not math.isclose(stimulus[key], value) for key, value in settings.items()
    ):
        return None
    # A clipped control suppresses changed-value commands. The old sine
    # reached the upper stop for half of every cycle, even with no analysis.
    if any(not 0 < value < 0.1 for at, value in updates if at >= marks[0]):
        return None
    tail = [(at, value) for at, value in updates if at > marks[3]]
    wraps = []
    for i, ((before, old), (after, new)) in enumerate(zip(tail, tail[1:])):
        if new <= old:
            if not old > 0.05 > new:
                return None
            wraps.append(i)
    if len(wraps) < 2:
        return None

    # Each wrap fell between two commands. Successive brackets must allow
    # the configured 1 Hz revolution. Ignore partial cycles at either end.
    cycle = 1 / stimulus["rate"]
    for i, j in zip(wraps, wraps[1:]):
        if not tail[j][0] - tail[i + 1][0] <= cycle <= tail[j + 1][0] - tail[i][0]:
            return None
    gaps = [tail[i + 1][0] - tail[i][0] for i in range(wraps[0], wraps[-1] + 1)]
    # This ramp moves past the matrix send threshold every tick. A control
    # missing every other command cannot redefine one period as two ticks.
    if any(round(gap * stimulus["tick_hz"]) != 1 for gap in gaps):
        return None
    return statistics.median(gaps)


def inspect_trial(data, duration):
    failure = []
    elapsed = None

    def incomplete(reason):
        result = {"state": "failed" if failure else "incomplete", "reason": ", ".join(failure + [reason])}
        if elapsed is not None:
            result["elapsed_s"] = elapsed
        return result

    if isinstance(data, dict) and data.get("unverified_commit"):
        return incomplete("trial commit missing from or contradicts runs.json")
    if (
        not isinstance(data, dict)
        or not isinstance(data.get("model"), str)
        or "Raspberry Pi 4" not in data["model"]
    ):
        return incomplete("Pi 4 board identification missing")
    if data.get("tier") != "high" or data.get("seconds") != duration or duration not in DURATIONS:
        return incomplete("running slot configuration differs")
    if (
        not number(data.get("rate"))
        or data["rate"] <= 0
        or data.get("frames") != duration * data["rate"]
        or (not number(data.get("loaded_seconds")) or abs(data["loaded_seconds"] - duration) > 0.01)
    ):
        return incomplete("full loaded slot unverified")
    faults = data.get("console_faults")
    xruns = data.get("xruns")
    if type(xruns) is int and xruns > 0:
        failure.append("analysis xruns %d" % xruns)
    if isinstance(faults, list):
        for fault in faults:
            if isinstance(fault, list) and len(fault) == 3 and fault[1] == "grey count":
                failure.append("%s: %s" % (fault[0], fault[2]))
    before, after = data.get("before"), data.get("after")
    slot = data.get("slot")
    if (
        not all(
            isinstance(v, list) and len(v) == 2 and all(type(n) is int and n >= 0 for n in v)
            for v in (before, after)
        )
        or after != [before[0] + 1, before[1]]
        or type(slot) is not int
        or not 1 <= slot <= 8
    ):
        return incomplete("analysis count or slot generation differs")
    expected = after[0] * 16 + slot - 1
    if data.get("poll") == expected + 8:
        failure.append("engine reported failure for this pass")
        return incomplete("no successful analysis duration")
    if (
        data.get("poll") != expected
        or data.get("was_active") is not True
        or data.get("prior_candidates") is not False
        or type(data.get("candidates")) is not int
        or data["candidates"] < 0
    ):
        return incomplete("fresh successful pass unverified")
    if not all(number(data.get(k)) for k in ("began", "ended")) or data["ended"] <= data["began"]:
        return incomplete("editor timing missing")
    elapsed = data["ended"] - data["began"]
    local_clock = "clock_source" in data or "receipts" in data or "receipt_count" in data
    if local_clock:
        trace = local_trace(data, elapsed)
        if trace is None:
            return incomplete("local command receipts do not establish unique analysis and reference windows")
        marks, hits, updates = trace
    else:
        marks, hits, updates = data.get("marks"), data.get("hits"), data.get("updates")
    if (
        not isinstance(marks, list)
        or len(marks) != 4
        or not isinstance(hits, list)
        or not isinstance(updates, list)
    ):
        return incomplete("timing traces missing")
    if not all(isinstance(v, list) and len(v) == 2 and all(map(number, v)) for v in updates):
        return incomplete("invalid LFO updates")
    update_times = [v[0] for v in updates]
    for seq in [marks, hits, update_times]:
        if len(seq) < 2 or not all(map(number, seq)) or any(b <= a for a, b in zip(seq, seq[1:])):
            return incomplete("empty or unordered clock trace")
    if not local_clock and not aligned_windows(data, marks, (hits, update_times)):
        return incomplete("clock windows do not match the editor pass and its reference")
    if not (
        type(xruns) is int
        and xruns >= 0
        and type(data.get("reference_xruns")) is int
        and data["reference_xruns"] >= 0
        and isinstance(faults, list)
        and data.get("console_complete") is True
        and data.get("restored") is True
    ):
        return incomplete("console, xrun or restoration observation missing")
    result = {"state": "failed" if failure else "measured", "reason": ", ".join(failure), "elapsed_s": elapsed}
    # Either measured window may lose deliveries, including the reference.
    result["update_period_s"] = drift_period(data, marks, updates)
    for name, (lo, hi) in (("reference", marks[2:]), ("analysis", marks[:2])):
        measure = {
            "hits": intervals(hits, lo, hi, HIT_PERIOD),
            "updates": intervals(update_times, lo, hi, result["update_period_s"]),
        }
        if not all(measure.values()):
            return incomplete("clock events do not bracket " + name)
        left = max(i for i, t in enumerate(update_times) if t <= lo)
        right = next(i for i, t in enumerate(update_times) if t >= hi)
        if len({v for _, v in updates[left : right + 1]}) < 2:
            return incomplete("both clocks and changing LFO values required in " + name)
        result[name] = measure
    if result["update_period_s"] is None:
        result["state"] = "failed" if failure else "incomplete"
        result["reason"] = ", ".join(
            failure + ["LFO missed periods unverified without a full unclipped reference cycle"]
        )
    return result


def row(trials):
    verdict = judge.NOT_YET
    lines = []
    for seconds in DURATIONS:
        r = inspect_trial(trials.get(seconds), seconds)
        if r["state"] == "failed":
            verdict = judge.FAILED
        if "analysis" in r:
            text = "%.4f s, analysis xruns %d, reference xruns %d" % (
                r["elapsed_s"],
                trials[seconds]["xruns"],
                trials[seconds]["reference_xruns"],
            )
            if r["state"] == "failed":
                text += ", failed: " + r["reason"]
            elif r["state"] == "incomplete":
                text += ", " + r["reason"]
            for phase in ("analysis", "reference"):
                for name in ("hits", "updates"):
                    stats = r[phase][name]
                    text += ", %s %s gap %.1f–%.1f ms" % (
                        phase,
                        name,
                        1000 * stats["min_gap_s"],
                        1000 * stats["max_gap_s"],
                    )
                    if stats["missed_periods"] is not None:
                        text += " (%d estimated missed periods)" % stats["missed_periods"]
        else:
            text = ("failed: " if r["state"] == "failed" else "unmeasured: ") + r["reason"]
            if "elapsed_s" in r:
                text += ", editor elapsed %.4f s" % r["elapsed_s"]
                for phase, key in (("analysis", "xruns"), ("reference", "reference_xruns")):
                    count = trials[seconds].get(key)
                    if type(count) is int and count >= 0 and not (phase == "analysis" and count > 0):
                        text += ", %s xruns %d" % (phase, count)
        lines.append("Pi 4 high/%d %s" % (seconds, text))
    return verdict, "; ".join(lines + ["CM3 observations and musical timing judgment remain open"])


# Run chunks as one matron command. The retained snapshot also gives a failed
# acquisition's finally block the identities needed to undo a partial setup.
KEEP = """
local S = rig.state()
assert(not rig_onset and S.lib.sequencer.play_state()=='stopped' and not S.scene_sequencer_enabled
  and not S.scene_transition_active and not S.undo and not S.lib.ui_modal.top()
  and rig.running() == '0000000' and not S.lib.factory.loading(), 'fixture needs an idle script')
assert(params:get('clock_source') == 1, 'internal clock required')
local slot, why = rig.file_start_slot(PATH)
assert(slot, why)
local k = {slot=slot, path=PATH, params={}, patterns={}, fills={}, letters=S.lib.pattern_letters.capture(),
  home=S.matrix[17].dest}
for i,route in ipairs(S.matrix) do
  assert(i==17 or route.dest~='drift_amount','another routing writes master drift')
end
local values = {clock_tempo=180, v1_seq_gate=4, v1_seq_division=1, v1_seq_swing=50, v1_seq_length=16, v1_seq_direction=1,
  v1_seq_misstep=0, v1_source=1, v1_mute=0, seq_chain=0, mutation_enabled=0, drift_amount=0.05,
  strata_lfo1_shape=4, strata_lfo1_mode=1, strata_lfo1_rate=1, strata_lfo1_offset=0,
  strata_lfo1_depth=50, strata_lfo1_depth_mod=1, strata_lfo1_rate_mod=1}
for n=1,6 do values['strata_lfo'..n]=0 end
for id in pairs(values) do k.params[id]=params:get(id) end
for v=1,#S.voices do
  k.patterns[v]=S.lib.sequencer.whole(v)
  k.fills[v]=S.seq_euclid[v]
end
k.values=values
rig_onset=k
print('rig-onset-kept '..slot)
"""

SETUP = """
local S,k=rig.state(),rig_onset
assert(S.lib.buffers.status(k.slot)=='empty' and rig.file_start_slot(k.path)==k.slot)
for n=1,6 do params:set('strata_lfo'..n,0) end
for id,value in pairs(k.values) do params:set(id,value) end
assert(S.lib.matrix.set_home(1,'drift_amount'))
for v=1,#S.voices do
  local levels={}
  for step=1,16 do levels[step]=v==1 and 12 or 0 end
  S.lib.pattern_letters.set_order_on(v,false)
  S.lib.sequencer.replace_whole(v,{levels=levels})
end
k.load_started=true
load_buffer(k.slot,k.path)
print('rig-onset-setup')
"""

# Matron timestamps the editor action and completion on Linux realtime.
# SC receives a marker at each window boundary. Fetching /b_info, console reads and SSH
# latency do not enter either duration. Empty candidate lists are valid.
MEASURE = """
local S,k=rig.state(),rig_onset
local ed,sl=S.lib.ui_slice_editor,S.lib.slices
local slot=k.slot
local function report()
  k.watch=nil
  print('rig-onset-reading '..rig.encode_json(k.reading))
end
local r={sent={},drift_stimulus={base=params:get('drift_amount'),shape=params:string('strata_lfo1_shape'),tick_hz=S.lib.lfos.LFO.step_hz,
  rate=params:get('strata_lfo1_rate'),depth=params:get('strata_lfo1_depth'),offset=params:get('strata_lfo1_offset')}}
local function mark(name)
  r.sent[#r.sent+1]=util.time()
  osc.send_crone('/rig/onset/'..name)
end
k.reading=r
assert(ed.open(slot))
ed.pick_row('mode')
assert(S.lib.samples.settings(slot).mode==1,'fixture did not load in off mode')
r.prior_candidates=(sl.candidates(slot)~=nil)
assert(not r.prior_candidates and not sl.analyzing(slot))
params:set('strata_lfo1',1)
pattern_toggle()
k.watch=clock.run(function()
  while S.lib.sequencer.play_state()=='armed' do clock.sleep(0.025) end
  assert(S.pattern_playing)
  clock.sleep(1)
  mark('analysis-start')
  _norns.audio_get_xrun_count()
  r.began=util.time()
  ed.turn_row('mode',2)
  r.was_active=sl.analyzing(slot)
  if r.was_active then
    repeat clock.sleep(0.001) until not sl.analyzing(slot) or util.time()-r.began>=DEADLINE
    if not sl.analyzing(slot) then r.ended=util.time() end
  end
  r.xruns=_norns.audio_get_xrun_count()
  mark('analysis-end')
  if not r.ended then report(); return end
  clock.sleep(0.1)
  local held=sl.candidates(slot)
  r.candidates=held and #held.frames or nil
  mark('reference-start')
  _norns.audio_get_xrun_count()
  r.reference_began=util.time()
  clock.sleep(r.ended-r.began)
  r.reference_ended=util.time()
  r.reference_xruns=_norns.audio_get_xrun_count()
  mark('reference-end')
  clock.sleep(3)
  report()
end)
"""

PUT_BACK = """
local S,k=rig.state(),rig_onset
assert(k)
if k.watch then clock.cancel(k.watch); k.watch=nil end
if S.lib.ui_slice_editor.is_open() then S.lib.ui_slice_editor.close(k.slot) end
if S.lib.sequencer.play_state()~='stopped' then pattern_toggle() end
rig.stop_all()
for n=1,6 do params:set('strata_lfo'..n,0) end
if k.load_started then
  local b=S.buffers[k.slot]
  assert(b.path==k.path or S.lib.buffers.status(k.slot)=='empty','slot ownership changed')
  if b.path==k.path then
    assert(S.lib.samples.store_file(k.path,{}))
  end
  clear_buffer(k.slot)
  assert(rig.release_file_start_samples(k.path),'fixture registry entry still present')
end
assert(S.lib.matrix.set_home(1,k.home))
for id,value in pairs(k.params) do if not id:match('^strata_lfo%d$') then params:set(id,value) end end
for v=1,#S.voices do S.lib.sequencer.replace_whole(v,k.patterns[v]); S.seq_euclid[v]=k.fills[v] end
S.lib.pattern_letters.apply_block(k.letters)
for n=1,6 do local id='strata_lfo'..n; params:set(id,k.params[id]) end
for id,value in pairs(k.params) do assert(math.abs(value-params:get(id))<1e-6,id) end
assert(S.matrix[17].dest==k.home and S.lib.buffers.status(k.slot)=='empty' and rig.running()=='0000000')
print('rig-onset-restored '..(k.load_started and 'cleared' or 'untouched'))
"""

# Matron util.time() uses gettimeofday; Date.gmtime.rawSeconds uses the
# same Linux realtime clock (SC 3.13 PyrUnixPrim.cpp). Keep a bracket for
# each musical delivery so a slow or preempted sample remains visible.
RECEIPTS_ON = SC_CLEAR_ONSET_OBSERVER + r"""
~rigOnsetReceipts = List.new(%d);
~rigOnsetFn = { |msg|
    var path=msg[0], kind, value=0, left, sc, right;
    kind=switch(path,
        '/command/retrigger', { if(msg[1] == 0) { "hit" } },
        '/command/setMasterDrift', { value=msg[1]; "update" },
        '/rig/onset/analysis-start', { "analysis-start" },
        '/rig/onset/analysis-end', { "analysis-end" },
        '/rig/onset/reference-start', { "reference-start" },
        '/rig/onset/reference-end', { "reference-end" }, { nil });
    if(kind.notNil and: { ~rigOnsetReceipts.size < %d }) {
        left=Date.gmtime.rawSeconds; sc=Main.elapsedTime; right=Date.gmtime.rawSeconds;
        ~rigOnsetReceipts.add([kind,left,sc,right,value])
    }
};
thisProcess.addOSCRecvFunc(~rigOnsetFn); "rig-onset-clock-on".postln
""" % (RECEIPT_LIMIT, RECEIPT_LIMIT)
RECEIPTS_READ = r"""
~rigOnsetReceipts.clump(24).do({ |rows|
    ("rig-onset-receipts " ++ rows.collect({ |row|
        row[0] ++ ":" ++ row.copyRange(1,4).collect({ |x| x.asFloat.asStringPrec(17) }).join(":")
    }).join(" ")).postln });
("rig-onset-end " ++ ~rigOnsetReceipts.size).postln
"""
RECEIPTS_OFF = SC_CLEAR_ONSET_OBSERVER + '"rig-onset-off".postln'


def read_receipts(reply):
    receipts = []
    for line in reply.splitlines():
        if line.startswith("rig-onset-receipts "):
            for item in line.split()[1:]:
                kind, left, sc, right, value = item.split(":")
                receipts.append([kind, float(left), float(sc), float(right), float(value)])
    count = int(reply_line(reply, "rig-onset-end "))
    if not 0 < count < RECEIPT_LIMIT or len(receipts) != count:
        raise norns.RigError("truncated onset clock receipt trace")
    return receipts, count


def reply_line(reply, prefix):
    lines = [line for line in reply.splitlines() if line.startswith(prefix)]
    if len(lines) != 1:
        raise norns.RigError("expected one %r reply, got %r" % (prefix, lines))
    return lines[0][len(prefix) :]


def script(rig, code, tag, wait=8):
    reply = rig.device.lua(" ".join(code.splitlines()), wait=wait, until=tag)
    return reply_line(reply, tag)


def engine_state(rig, slot):
    expression = (
        r"[Crone.engine.areaState[\onsets][\analyses][%d],Crone.engine.slotChanges[%d],"
        r"Crone.engine.bufferFrames[%d],Crone.engine.bufferSampleRates[%d],"
        '(Crone.engine.bufferOnsetsPoll.value ? -1)].join(",")'
    )
    fields = rig.device.sc_value(expression % ((slot - 1,) * 4)).split(",")
    return [int(fields[0]), int(fields[1])], int(fields[2]), float(fields[3]), float(fields[4])


def wait_empty(rig, slot, minimum_generation=0):
    # The Lua status clears immediately. The engine snapshots its generation
    # when starting a load/analysis, and a rename already handed to the mover
    # can still replace or unlink a sidecar after the clear is acknowledged.
    query = r"""{
        var e=Crone.engine, i=%d;
        var quiet=[e.peaksPath(i),e.onsetsPath(i)].every({ |p|
            e.pathRenames[File.realpath(p.dirname) +/+ p.basename].isNil });
        if(e.bufferFrames[i]==0 and: { quiet }
            and: { e.areaState[\waveform][\pendingActions][i].isNil }) { e.slotChanges[i] } { -1 }
    }.value""" % (slot - 1)
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        generation = int(rig.device.sc_value(query))
        if generation >= minimum_generation:
            return generation
        time.sleep(0.1)
    raise norns.RigError("engine did not acknowledge empty slot and finished sidecar writes")


def read_consoles(paths):
    complete = len(paths) == 2
    faults = []
    for path in paths:
        try:
            with open(path, encoding="utf-8", errors="replace") as handle:
                lines = [consoles.STAMP.sub("", line, count=1).strip() for line in handle]
        except OSError:
            complete = False
            continue
        markers = [
            (i, line) for i, line in enumerate(lines) if line in ("onset-console-start", "onset-console-end")
        ]
        if [m for _, m in markers] != ["onset-console-start", "onset-console-end"]:
            complete = False
        if markers and markers[0][1] == "onset-console-start":
            end = markers[1][0] if len(markers) > 1 else len(lines)
            observed = lines[markers[0][0] + 1 : end]
            if any(line.startswith("rig-console:") for line in observed):
                complete = False
            for kind, line in consoles.scan(observed):
                faults.append([os.path.basename(path), kind, line])
    return complete, faults


def console_present(paths):
    return read_consoles(paths)[0]


def console_mark(rig, name):
    tag = "onset-console-" + name
    script(rig, "print('%s')" % tag, tag)
    reply_line(rig.device.sc('"%s".postln' % tag, until=tag), tag)


@contextmanager
def observer(device, start, started, stop, stopped):
    # A lost acknowledgement can leave a successfully installed callback.
    try:
        reply_line(device.sc(start, until=started), started)
        yield
    finally:
        reply_line(device.sc(stop, until=stopped), stopped)


def capture(rig, out, slot):
    out["loaded_seconds"], _ = section3.wait_loaded(rig, slot, limit=400)
    out["before"], out["frames"], out["rate"], _ = engine_state(rig, slot)
    if out["frames"] != out["seconds"] * out["rate"]:
        raise norns.RigError("fixture did not fill the slot")
    try:
        rig.listen("12/transients-%d-%d" % (out["seconds"], out["started_ns"]))
        console_mark(rig, "start")
        out["clock_source"] = "linux-realtime"
        with observer(rig.device, RECEIPTS_ON, "rig-onset-clock-on", RECEIPTS_OFF, "rig-onset-off"):
            out.update(
                json.loads(
                    script(
                        rig,
                        MEASURE.replace("DEADLINE", str(WATCH_SECONDS)),
                        "rig-onset-reading ",
                        wait=WATCH_SECONDS * 2 + 10,
                    )
                )
            )
            out["after"], _, _, out["poll"] = engine_state(rig, slot)
            reply = rig.device.sc(RECEIPTS_READ, wait=15, until="rig-onset-end ")
            out["receipts"], out["receipt_count"] = read_receipts(reply)
        console_mark(rig, "end")
    finally:
        paths, _ = rig.quiet()
        out["consoles"] = [os.path.relpath(p, rig.out) for p in paths]
        out["console_complete"], out["console_faults"] = read_consoles(paths)


def recoverable_pending(entry):
    """The exact automatic row older replay wrote for an unidentified trial."""
    return (isinstance(entry, dict) and entry.get("verdict") == judge.NOT_YET and entry.get("evidence") == ""
            and not entry.get("override") and entry.get("what") == row({})[1])


def judgment(rig, live_source=None):
    """A duration measured on a different commit cannot complete this commit's pair."""
    import rejudge
    runs = rig.read_json("runs.json", {})
    sources = {}
    trials, files, partial = {}, {}, []
    for seconds in DURATIONS:
        name = "12/transients-%d.json" % seconds
        trial = rig.read_json(name, None)
        if isinstance(trial, dict):
            sources[name] = trial
        if not isinstance(trial, dict) or type(trial.get("started_ns")) is not int:
            if trial is not None or os.path.isfile(os.path.join(rig.out, name)):
                partial.append(name)
            continue
        record = runs.get(name) if isinstance(runs, dict) else None
        commit = record.get("commit") if isinstance(record, dict) else None
        files[seconds] = [name]
        if not commit or trial.get("commit") != commit:
            trials[seconds] = {"unverified_commit": True, "commit": commit, "started_ns": trial["started_ns"]}
            continue
        trial = dict(trial, console_complete=False, console_faults=[])
        source = trial.get("consoles")
        directory = "12/transients-%d-%d/" % (seconds, trial["started_ns"])
        if isinstance(source, list) and len(source) == 2:
            paths = []
            for kind, path in zip(("matron", "sclang"), source):
                if (
                    isinstance(path, str)
                    and re.fullmatch(directory + kind + r"-[0-9]{6}\.txt", path)
                    and isinstance(runs.get(path), dict)
                    and runs[path].get("commit") == commit
                ):
                    paths.append(os.path.join(rig.out, path))
                    files[seconds].append(path)
            trial["console_complete"], trial["console_faults"] = read_consoles(paths)
        trials[seconds] = trial
    latest = max(trials.values(), key=lambda t: t["started_ns"], default={})
    commit = latest.get("commit")
    same = {s: t for s, t in trials.items() if t["commit"] == commit}
    evidence = [f for s in same for f in files[s]] or partial
    selected = {name: trial for name, trial in sources.items() if name in evidence}
    if live_source is None and len(selected) == 1:
        live_source = next(iter(selected))
    rig.verdict("12.3", *judge.transients_time(same), evidence=", ".join(evidence),
                kept=rejudge.capture_probe(rig, "12.3", evidence, selected, live_source))
    return 0


def release_token(rig, path):
    # KEEP can publish its snapshot before the reply reaches the host.
    code = (
        "local state='absent'; if rig_onset then if rig_onset.path==%s then "
        "rig_onset=nil; state='released' else state='foreign' end end; print('rig-onset-token '..state)"
    )
    state = script(rig, code % norns.lua_quote(path), "rig-onset-token ")
    if state not in ("released", "absent", "foreign"):
        raise norns.RigError("cannot establish fixture token owner")
    return state


def restore_fixture(rig, slot, snapshot):
    # The matron fixture can still stop and restore every sound control if
    # sclang has crashed. Keep the backups until both sides are verified.
    try:
        before_clear, _, _, _ = engine_state(rig, slot)
    finally:
        action = script(rig, PUT_BACK, "rig-onset-restored ")
    if action not in ("cleared", "untouched"):
        raise norns.RigError("missing slot restoration result")
    wait_empty(rig, slot, before_clear[1] + int(action == "cleared"))
    script(rig, WAIT_WRITERS, "rig-onset-writers-idle", wait=20)
    norns.put_back_files(rig, snapshot)


def transients_time(rig):
    state = rig.status()
    seconds = int(state.get("slot_seconds", 0))
    out = dict(
        model=section7.board_model(rig),
        tier=state.get("tier"),
        seconds=seconds,
        commit=rig.this_run().get("commit"),
        started_ns=time.time_ns(),
        restored=False,
    )
    if seconds not in DURATIONS or out["tier"] != "high" or "Raspberry Pi 4" not in out["model"]:
        raise norns.RigError("12.3 requires a Pi 4 already running high/16 or high/300")
    window = (rig.read_json("expected.json", {}) or {}).get("set_aside")
    if not isinstance(window, str) or not re.fullmatch(r"strata-kept-\d{4}-\d{2}-\d{2}", window):
        raise norns.RigError("12.3 needs the rig's open disposable-data window")
    rig.device.ssh("test -d dust/data/" + window + " && test -d dust/data/strata")
    if (
        rig.device.lua_value("type(rig.file_start_slot)..' '..type(rig.release_file_start_samples)")
        != "function function"
    ):
        raise norns.RigError("12.3 requires the reviewed section 8 slot and sample registry helpers")
    source = section1388.long_300(rig)
    # A distinct path gives this run its own registry entry, even when the
    # long signal has edited markers from an earlier step. Hard links share the PCM.
    directory = rig.device.ssh("mktemp -d " + norns.RIG_AUDIO + "/onsets-XXXXXXXX").strip()
    if not re.fullmatch(re.escape(norns.RIG_AUDIO) + "/onsets-[A-Za-z0-9]{8}", directory):
        raise norns.RigError("unrecognized scratch directory")
    name = directory + "/signal.wav"
    path = norns.home() + "/" + name
    snapshot = None
    slot = None
    try:
        rig.device.ssh("ln -- " + shlex.quote(source) + " " + shlex.quote(name))
        slot = int(script(rig, KEEP.replace("PATH", norns.lua_quote(path)), "rig-onset-kept "))
        out["slot"] = slot
        files = ["buf%d.peaks" % slot, "buf%d.onsets" % slot, "buffers.data", "samples.data", "matrix.data"]
        script(rig, WAIT_WRITERS, "rig-onset-writers-idle", wait=20)
        wait_empty(rig, slot)
        snapshot = norns.keep_files(rig, [(section1388.DATA, f) for f in files])
        script(rig, SETUP, "rig-onset-setup")
        capture(rig, out, slot)
    except (OSError, ValueError, norns.RigError) as error:
        out["acquisition_error"] = str(error)
        raise
    finally:
        try:
            if snapshot is not None:
                restore_fixture(rig, slot, snapshot)
            release_token(rig, path)
            rig.device.ssh("rm -f -- " + shlex.quote(name) + " && rmdir -- " + shlex.quote(directory))
            out["restored"] = True
        except (OSError, ValueError, norns.RigError) as error:
            out["restore_error"] = str(error)
            out["fixture_path"] = path
            raise
        finally:
            out["engine_broken"] = rig.engine_broken
            rig.save_json(SECTION, "transients-%d" % seconds, out)
            judgment(rig, live_source="12/transients-%d.json" % seconds)
    return 0


WAIT_WRITERS = """
clock.run(function()
  local S=rig.state()
  local function up(f,name)
    for i=1,100 do local n,v=debug.getupvalue(f,i); if not n then return end; if n==name then return v end end
  end
  local store=up(S.lib.samples.bind,'schedule_save')
  local writer=up(store,'holder')
  assert(writer,'sample writer state unread')
  local start=util.time()
  while S.buffer_file.save_clock or S.matrix_save_clock or writer.save_clock do
    if util.time()-start>15 then return end
    clock.sleep(0.05)
  end
  print('rig-onset-writers-idle')
end)
"""
