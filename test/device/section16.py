"""Section 16 of #6 (the high tier's reverb freeze), by ear (`step
reverb_hold`, 16.1, and `reverb_moves`, 16.2): voice 1 a saw at 220 Hz
(sound A) and voice 7 a fixed harmonic wave at 990 Hz (sound B, between A's harmonics),
each with its dry level at 0 and only its reverb send, so Strata's output
is the reverb's return alone; the other voices muted, the scene tour and
the patterns stopped. Recorded stereo click pairs bracket the live take's
commands and the frozen parameter changes and their controls. A silent
release's acoustic fall measures its decay. Voices 1
and 7's params, every mute and the globals set are kept in `rig_kept4`
(section4's keep) and put back, the freeze released first. The bypass, CPU and standard-tier cases use a
private checked PSET snapshot and keep independent evidence for each observation."""
from contextlib import contextmanager
import json
import math
import os
import re
import subprocess
import sys
import time
import uuid

import judge
import live_return
import toggle_frames
import norns
import reverb_snapshot
import section4
import wavmeasure

SECTION = "16"
CAPTURE_ERRORS = (norns.RigError, OSError, ValueError, RuntimeError, subprocess.TimeoutExpired)
OPERATOR_INTERRUPTS = (KeyboardInterrupt, SystemExit)  # Ctrl-C and Rig's SIGTERM/SIGHUP handlers
GLOBALS = section4.GLOBALS + ("reverb_damp", "reverb_freeze")
TYPE_SAW = 11
A_HZ, B_HZ = 220.0, 990.0
# A fixed harmonic stack near the eight-harmonic table. Keep B's grain
# reads in phase and its stereo position fixed through each comparison.
B_SOURCE = dict(type=section4.TYPE_WAVE, morph=.43, morphDepth=0, detune=0, grain_spread=0, pan_wander=0)
B_BAND = (970.0, 1010.0)  # B's fundamental; A's harmonics are 880 and 1100 Hz
SIZE, DAMP, SMALL_SIZE = 0.8, 0.5, 0.3
HOLD_S = 60.0  # 16.1: frozen for a minute
CLICK_PROOF_AMP = 0.05  # the injected pair's scale: about 7 dB over the frozen tail's RMS (-33 dB)
LIVE_STEP_S = 0.5  # the windows read for the return to the live reverb
LIVE_REF_S = (5.0, 8.0)  # the live reverb's reference: this long after the commanded release
STOP_GUARD_S = 2.0  # the hold judged from this long after the freeze (the sound stops 0.5 s after it)
STAGE_SETTLE_S = 0.7  # keep the existing settling time after each 16.2 command
STAGE_MIN_S = 2.0  # the shorter of the original live control's two comparison windows
STAGE_FFT_SIZE = 4096  # one complete spectrum must fit inside each guarded interval
RELEASE_GUARD_S = 0.3  # and up to this long before the release's fall is found


def inject_pair(amp):
    """sclang: a pair of clicks exactly 1 s apart at `amp` after the master."""
    import sections  # (sections imports this module)
    return sections.INJECT_PAIR.replace("* 0.5 * e", "* %g * e" % amp)


def back_seconds(distances, step_s, close_db):
    """The start of the first window from which every window is within
    close_db of the live reverb (s from the first); None if never."""
    for index in range(len(distances)):
        if all(d <= close_db for d in distances[index:]):
            return index * step_s
    return None


def begin(rig, cleanup_errors=None, out=None):
    snapshot = reverb_snapshot.keep_parameters(rig, GLOBALS)
    if out is not None:
        out["parameter_snapshot"] = snapshot
    try:
        rig.report('rig.stop_all(); params:set("reverb_freeze", 0); for v = 2, 7 do params:set("v" .. v .. "_mute", 1) end; '
                   'params:set("drift_amount", 0); params:set("filter_mix", 0); params:set("shimmer_delay", 0); '
                   'params:set("shimmer_reverb", 0); params:set("delay_mix", 0); params:set("reverb_bypass", 0); '
                   'params:set("reverb_mix", 1); params:set("reverb_size", %g); params:set("reverb_damp", %g); '
                   'rig.status()' % (SIZE, DAMP), "status")
        # B first: voice_plain stops every voice
        section4.voice_plain(rig, voice=7, source=1, **B_SOURCE, freq=B_HZ, dry=0, delay_send=0, reverb_send=1)
        section4.voice_plain(rig, voice=1, source=1, type=TYPE_SAW, freq=A_HZ, dry=0, delay_send=0, reverb_send=1)
        return {"voices": {str(v): {key: rig.device.lua_value('params:string("v%d_%s")' % (v, key))
                                   for key in ("type", "freq", "source", "dry", "reverb_send", "mute")} for v in (1, 7)},
                "tier": rig.device.lua_value("rig.state().performance.tier")}
    except BaseException as source_error:
        if cleanup_errors is None:
            cleanup_errors = []

        def failed(action, error):
            cleanup_errors.append((action, error))

        try:
            end(rig, failed, snapshot)
        except BaseException as restore_error:
            failed("restore", restore_error)
        if cleanup_errors:
            raise source_error from cleanup_errors[0][1]
        raise


def end(rig, failed, snapshot):
    if not snapshot:
        raise norns.RigError("missing reverb parameter snapshot")
    try:
        reverb_snapshot.stop(rig, snapshot)
    except CAPTURE_ERRORS + OPERATOR_INTERRUPTS as error:
        failed("restore stop", error)
    try:
        time.sleep(0.5)
    except OPERATOR_INTERRUPTS as error:
        failed("restore settle", error)
    try:
        reverb_snapshot.put(rig, snapshot)
    except CAPTURE_ERRORS + OPERATOR_INTERRUPTS as put_error:
        failed("restore", put_error)
        try:
            reverb_snapshot.allow_retry(rig, snapshot)
        except CAPTURE_ERRORS + OPERATOR_INTERRUPTS as retry_error:
            failed("restore retry", retry_error)


def play(rig, voice):
    rig.report("toggle_voice(%d); rig.status()" % voice, "status")


def stop(rig):
    rig.report("rig.stop_all(); rig.status()", "status")


def sets(rig, **values):
    """The params set; the wall time just after the set was sent."""
    section4.sets(rig, **values)
    return time.time()


def wait_until(moment):
    time.sleep(max(0.0, moment - time.time()))


def finish_channels(rig, handle):
    path, summary = rig.record_finish(handle, SECTION, keep=True)
    try:
        rate, channels = wavmeasure.read_wav(path)
        return rate, channels, summary
    finally:
        if not handle.get("keep_raw") and not os.environ.get("RIG_KEEP_WAVS"):
            os.remove(path)


def returned(readings, channel):
    """One output of a capture. Missing evidence stays missing in a partial stereo take."""
    return readings[channel] if channel < len(readings) else {}


def click_times(summary, channel):
    return returned(summary["channels"], channel).get("clicks")


def figures(samples, rate, start_s, end_s):
    return wavmeasure.span_figures(samples, rate, start_s, end_s, extra=B_BAND, size=STAGE_FFT_SIZE)


def rounded(value, digits=2):
    if isinstance(value, dict):
        return {k: rounded(v, digits) for k, v in value.items() if k != "bands_db"}
    if isinstance(value, float):
        return round(value, digits)
    return value


def tail_seconds(measure):
    return round(measure["seconds_to_minus_40_db"], 3) if measure["reached"] else None


def unfrozen_tail(rig, name, stereo=False):
    """A plays into the reverb, then stops: the tail's seconds to -40 dB
    and its trend over its first 1.5 s (the hold measure's proof)."""
    play(rig, 1)
    time.sleep(3)
    handle = rig.record_start(10, name)
    time.sleep(4)
    stop(rig)
    rate, channels, _ = finish_channels(rig, handle)
    if stereo:
        return stereo_tails(channels, rate)
    return [control_tail(samples, rate) for samples in channels[:2]]


def control_tail(samples, rate):
    fall = wavmeasure.fall_start(samples, rate)
    if fall is None:
        return {"fall_s": None}
    tail = wavmeasure.tail(samples, rate, fall)
    trend = wavmeasure.hold_trend(samples[int(fall * rate):int((fall + 1.5) * rate)], rate, window_s=0.25)
    return {"fall_s": round(fall, 3), "tail_s": tail_seconds(tail), "cut": tail["cut"],
            "drop_db": round(tail["max_drop_db"], 2), "after": tail["after_crossing"], "hold": rounded(trend)}


def frozen_hold(rig, name):
    """16.1's hold: A frozen, stopped, held HOLD_S, released with nothing playing."""
    play(rig, 1)
    time.sleep(3)
    handle = rig.record_start(HOLD_S + 16, name)
    time.sleep(4)
    frozen_at = sets(rig, reverb_freeze=1)
    time.sleep(0.5)
    stop(rig)
    wait_until(frozen_at + HOLD_S)
    released_at = sets(rig, reverb_freeze=0)
    rate, channels, summary = finish_channels(rig, handle)
    return [held_channel(samples, rate, released_at - frozen_at, click_times(summary, i))
            for i, samples in enumerate(channels[:2])]


def held_channel(samples, rate, held_s, clicks):
    out = {"clicks": len(clicks) if clicks is not None else None, "held_s": round(held_s, 2)}
    fall = wavmeasure.fall_start(samples, rate)
    if fall is None:
        return dict(out, release_tail_s=None)
    start = fall - held_s + STOP_GUARD_S
    trend = wavmeasure.hold_trend(samples[int(max(0, start) * rate):int((fall - RELEASE_GUARD_S) * rate)], rate)
    tail = wavmeasure.tail(samples, rate, fall)
    return dict(out, fall_s=round(fall, 3), hold=rounded(trend), release_tail_s=tail_seconds(tail),
                release_cut=tail["cut"])


def clock_pair(summary, limit, start=0):
    """The same one-second calibration pair on both channels in the selected span."""
    import sections
    channels = summary["channels"][:2]
    pairs = [sections.pair_found([click for click in (c.get("clicks") or []) if start <= click[0] <= limit]) for c in channels]
    if len(pairs) == 2 and all(pairs) and all(abs(a - b) <= sections.PLACE_TOLERANCE_S
                                              for a, b in zip(*pairs)):
        return pairs[0]


def b_band_windows(samples, rate, start_s, end_s, size):
    """Time and B-band power in overlapping FFTs wholly inside this
    interval. Include the window ending exactly at its far edge."""
    first, last = int(start_s * rate), min(len(samples), int(end_s * rate)) - size
    if last < first:
        return []
    starts = list(range(first, last, size // 2)) + [last]
    return [(offset / rate, wavmeasure.bands_of(wavmeasure.power_spectrum(samples, offset, size),
                                                 rate, [B_BAND], size)[0]) for offset in starts]


def b_band_scan(samples, rate, b, release, error):
    # About 50 to 100 ms per window: narrow enough to separate B from A's
    # harmonics and at least half overlap, including both closed-gate edges.
    size = wavmeasure.band_rise_fft_size(int(rate * wavmeasure.RISE_WINDOW_MS / 2000))
    before = b_band_windows(samples, rate, b - 3, b - error, size)
    closed = b_band_windows(samples, rate, b - error, release - error, size)
    opened = b_band_windows(samples, rate, release - error, release + LIVE_REF_S[1], size)
    reference = b_band_windows(samples, rate, release + LIVE_REF_S[0], release + LIVE_REF_S[1], size)
    if not all((before, closed, opened, reference)):
        return None
    baseline = max(level for _, level in before)
    strongest, peak = max(closed, key=lambda pair: pair[1])
    live_floor = min(level for _, level in reference)
    # After the last weak window, every window through the end of the live
    # reference must sound like B. Count the whole weak window in the bound.
    settled = [level for t, level in closed if t >= b + error + 0.5]
    # Hann sum of squares = 3*(size-1)/8; double the one-sided B-band power.
    dbfs = wavmeasure.power_db(2 / (size * 3 * (size - 1) / 8))
    absent = [(t, level) for t, level in opened if t > release + error + judge.LIVE_BACK_S
              and level - baseline <= judge.SAME_BAND_DB]
    missing = None
    if absent:
        t, level = min(absent, key=lambda pair: pair[1])
        missing = {"start_s": t, "end_s": t + size / rate, "rise_db": level - baseline}
    weak = [t for t, level in opened if level < live_floor - judge.LIVE_CLOSE_DB]
    return {"window_s": size / rate, "after_deadline_missing": missing, "hop_s": size / (2 * rate), "frozen_peak_s": strongest,
            "live_floor_dbfs": live_floor + dbfs, "settled_floor_dbfs": min(settled) + dbfs if settled else None,
            "settled_floor_rise_db": min(settled) - baseline if settled else None,
            "frozen_peak_rise_db": round(peak - baseline, 2), "live_floor_rise_db": round(live_floor - baseline, 2),
            "back_s": max(0, weak[-1] + size / rate - release) if weak else 0}


def live_figures(samples, rate, out):
    """Read windows placed by the commands. B's audible entry is a separate observation."""
    b, release = out["b_s"], out["release_s"]
    error = out.get("clock_error_s", 0)
    start = b - 3.0
    if start < 0 or release + LIVE_REF_S[1] > len(samples) / rate or release - b <= 1 + 2 * error:
        return out
    entered = wavmeasure.band_rise(samples[int(start * rate):], rate, B_BAND)
    before = figures(samples, rate, start, b - error - RELEASE_GUARD_S)
    with_b = figures(samples, rate, b + error + 0.5, release - error - RELEASE_GUARD_S)
    live = figures(samples, rate, release + LIVE_REF_S[0], release + LIVE_REF_S[1])
    distances = [wavmeasure.band_change_db(figures(samples, rate, release + i * LIVE_STEP_S,
                                                   release + (i + 1) * LIVE_STEP_S), live, keep_level=True)
                 for i in range(int(LIVE_REF_S[0] / LIVE_STEP_S))]
    spread = [wavmeasure.band_change_db(figures(samples, rate, release + LIVE_REF_S[0] + i * LIVE_STEP_S,
                                                release + LIVE_REF_S[0] + (i + 1) * LIVE_STEP_S), live, keep_level=True)
              for i in range(int((LIVE_REF_S[1] - LIVE_REF_S[0]) / LIVE_STEP_S))]
    scan = b_band_scan(samples, rate, b, release, error)
    fft = wavmeasure.band_rise_fft_size(int(rate * wavmeasure.RISE_WINDOW_MS / 1000))
    release_bounds = live_return.bounds(out)
    if release_bounds:
        out["grid"] = live_return.clock_grid(samples, rate, release_bounds, live_return.broadband_reference(out))
        out["flat_tops"] = wavmeasure.flat_tops(samples[int(start * rate):])["runs"]
    return dict(out, b_scan=scan, entered_s=None if entered is None else round(start + entered, 3), entry_window_s=fft / rate,
                back_s=back_seconds(distances, LIVE_STEP_S, judge.LIVE_CLOSE_DB),
                distances=[round(d, 2) for d in distances], live_spread_db=round(max(spread), 2),
                frozen_distance_db=round(wavmeasure.band_change_db(with_b, live, keep_level=True), 2),
                frozen_rise_db=round(with_b["extra_db"] - before["extra_db"], 2),
                live_rise_db=round(live["extra_db"] - before["extra_db"], 2))


def clock_origin(first, first_times, last, last_times):
    """Possible workstation times at sample zero. Disjoint brackets reveal
    a slipped recording; retain the full uncertainty of both measurements."""
    lo1, hi1 = (t - first[0] for t in first_times)
    lo2, hi2 = (t - last[0] for t in last_times)
    if max(lo1, lo2) <= min(hi1, hi2):
        return min(lo1, lo2), max(hi1, hi2)


def time_marker(rig):
    mark_start = time.monotonic()
    # onFree acknowledges the server ending the marker, even when compilation
    # or node placement was delayed. Its second impulse sounds 1 s after its
    # first. Subtract only that guaranteed second from the latest possible
    # onset; the 50 ms following it is included in the uncertainty.
    reply = rig.device.sc('({ var node = { var t = Impulse.ar(0); '
                          'var e = Line.ar(1, 1, 1.05, doneAction: 2); '
                          '((t + DelayN.ar(t, 1, 1)) * e * %g) ! 2 '
                          '}.play(RootNode(Crone.server), 0, nil, \\addToTail); '
                          'node.onFree({ "rig-clock-ended".postln }); }.value)' % CLICK_PROOF_AMP,
                          wait=5, until="rig-clock-ended")
    mark_end = time.monotonic() - 1.0
    if "rig-clock-ended" in (line.strip() for line in reply.splitlines()) and mark_start <= mark_end:
        return mark_start, mark_end


def live_setup(rig, shimmer):
    setup = dict(identify(rig), host=rig.device.host, requested_shimmer=shimmer)
    for key, value in (("size", SIZE), ("damp", DAMP), ("shimmer", shimmer)):
        setup[key] = read_stage(rig, key, value)
    checks = ['math.abs(params:get("v%d_%s") - %g) < 0.000001' % (v, key, val)
              for v, settings in ((1, dict(type=TYPE_SAW, freq=A_HZ)), (7, dict(B_SOURCE, freq=B_HZ)))
              for key, val in dict(settings, source=1, dry=0, delay_send=0, reverb_send=1, mute=0).items()]
    setup["b_source"] = "fixed-wave"
    setup["voices"] = rig.device.lua_value(" and ".join(checks))
    return setup


def live_event(rig, out, action, before=0, after=1):
    # Only this SSH exchange crosses the network. The helper times its two
    # local REPLs on the device's monotonic clock, also used for both marks.
    reply = rig.device.ssh("python3 -B dust/code/strata/test/device/reverb_clock.py %s %d %d"
                           % (action, before, after), timeout=25)
    event = json.loads(reply)
    out["command_times_s"][action] = event["times"]
    observed = out["observed"]
    if action == "b":
        out["before_b_tree"] = event.get("tree")
    if action not in ("opening", "closing"):
        observed["before_" + action] = event["before"]
    observed["b_playing" if action == "b" else action] = event["after"]
    if event.get("error"):
        raise norns.RigError(action + ": " + event["error"])


def live_channels(out, rate, channels, summary, pre_roll):
    import sections

    def pairs(start, end):
        return [sections.pair_found([(t, v) for t, v in click_times(summary, i) or [] if start <= t <= end])
                for i in range(2)]

    def stereo(found):
        return all(found) and all(abs(a - b) <= sections.PLACE_TOLERANCE_S for a, b in zip(*found))

    times = out["command_times_s"]
    opening, closing = times.get("opening"), times.get("closing")
    first, last = pairs(0, pre_roll), [None, None]
    if any(first) and ordered(opening) and ordered(closing):
        expected = closing[0] - opening[0] + next(p[0] for p in first if p)
        last = pairs(expected - 1, expected + 2)
    readings = []
    for i in range(2):
        clicks = click_times(summary, i)
        row = dict(out, detected_clicks_s=[t for t, _ in clicks] if clicks is not None else None,
                   detected_pairs_s={"opening": first[i], "closing": last[i]},
                   stereo_clock=bool(stereo(first) and stereo(last)),
                   clock_pair_s=first[i] if not all(first) or stereo(first) else None,
                   closing_pair_s=last[i] if not all(last) or stereo(last) else None)
        readings.append(row)
        placed = live_return.placement(row)
        if not placed or i >= len(channels):
            continue
        b, release, error = placed
        row["clock_error_s"] = error
        if error > wavmeasure.RISE_WINDOW_MS / 1000:
            continue
        row.update(b_s=sum(b) / 2, release_s=sum(release) / 2)
        row["clicks"] = sum(all(abs(t - m) > sections.PLACE_TOLERANCE_S for m in first[i] + last[i])
                            for t, _ in clicks)
        musical = channels[i][:int((last[i][0] - RELEASE_GUARD_S) * rate)]
        row.update(live_figures(musical, rate, row))
    return readings


@contextmanager
def live_wav(rig, handle):
    """Keep the local raw file until all of its live measurements return."""
    path, summary = rig.record_finish(handle, SECTION, keep=True)
    rate, channels = wavmeasure.read_wav(path)
    yield rate, channels, summary
    if not os.environ.get("RIG_KEEP_WAVS"):
        os.remove(path)


def retain_live_recording(rig, handle, out, status, error=None):
    """File the interrupted or unread take independently of the musical verdict."""
    recording = out["recording"]
    path = os.path.join(rig.out, SECTION, recording + ".wav")
    receipt = dict(out, status=status, host=rig.host, remote=handle["remote"], wav=None,
                   started=handle["started"], seconds=handle["seconds"])
    if error:
        receipt["error"] = str(error)
    if status == "interrupted" and not os.path.isfile(path):
        try:
            # The audio was reset before this wait. Leave the bytes unjudged.
            rig.record_finish(handle, SECTION, keep=True, analyze=False)
        except CAPTURE_ERRORS + OPERATOR_INTERRUPTS as failure:
            receipt["error"] = str(failure) or type(failure).__name__
    if os.path.isfile(path):
        receipt["wav"] = os.path.relpath(path, rig.out)
    try:
        saved = rig.save_json(SECTION, recording + "-recovery", receipt)
        rig.log("Live recording %s: %s" % (status, saved))
    except CAPTURE_ERRORS + OPERATOR_INTERRUPTS as failure:
        print("Could not save live recording recovery: %s; local %s; device %s:%s" %
              (failure, path, rig.host, handle["remote"]), file=sys.stderr)


def released_live(rig, name, kind="normal", shimmer=0):
    """Measure the two marks and each B/release command on the same device clock."""
    out = {"trial": name, "kind": kind, "setup": live_setup(rig, shimmer),
           "clock_source": "device-monotonic", "observed": {}, "command_times_s": {}}
    started = time.monotonic()
    handle = rig.record_start(50 if kind == "delayed" else 43, name + "-" + uuid.uuid4().hex, isolate_signals=True)
    out["recording"] = handle["name"]
    try:
        return read_live_arm(rig, handle, started, out)
    except OPERATOR_INTERRUPTS:
        retain_live_recording(rig, handle, out, "interrupted")
        raise


def read_live_arm(rig, handle, started, out):
    observed, kind = out["observed"], out["kind"]
    pre_roll = 0
    closed = False

    def reset():
        interrupted = isinstance(sys.exc_info()[1], OPERATOR_INTERRUPTS)
        try:
            rig.report('rig.stop_all(); params:set("reverb_freeze", 0); rig.status()', "status")
        except CAPTURE_ERRORS + OPERATOR_INTERRUPTS as error:
            if isinstance(error, OPERATOR_INTERRUPTS) and not interrupted:
                raise
            out["read_error"] = (out.get("read_error", "") + " resetting the arm: " + str(error)).strip()

    try:
        time.sleep(3)
        live_event(rig, out, "opening")
        time.sleep(0.5)
        pre_roll = time.monotonic() - started
        observed["initial_frozen"] = read_stage(rig, "frozen", 0)
        play(rig, 1)
        time.sleep(3)
        observed["a_playing"] = read_stage(rig, "playing", 1)
        frozen = int(kind != "unchanged")
        sets(rig, reverb_freeze=frozen)
        observed["hold"] = read_stage(rig, "frozen", frozen)
        time.sleep(0.5)
        stop(rig)
        observed["a_stopped"] = read_stage(rig, "stopped", 1)
        time.sleep(3)
        live_event(rig, out, "b", 0, 1)
        time.sleep(5)
        held = int(kind == "delayed")
        live_event(rig, out, "release", frozen, held)
        if held:
            time.sleep(4)
            live_event(rig, out, "delayed", 1, 0)
        close_after = time.monotonic() + LIVE_REF_S[1] + 2
        if out["setup"].get("b_source") == "fixed-wave":
            time.sleep(4)
            try:
                reply = rig.device.ssh("python3 -B dust/code/strata/test/device/reverb_clock.py spectrum 0 0", timeout=9)
                out["source_spectrum"] = json.loads(reply)
            except CAPTURE_ERRORS as error:
                out["source_spectrum"] = {"error": str(error)}
        time.sleep(max(0, close_after - time.monotonic()))
        live_event(rig, out, "closing")
        closed = True
    except CAPTURE_ERRORS as error:
        out["read_error"] = str(error)
    finally:
        if not closed:
            reset()
    readings = None
    try:
        with live_wav(rig, handle) as (rate, channels, summary):
            if closed:
                reset()
                closed = False
            readings = live_channels(out, rate, channels, summary, pre_roll)
        return readings
    except CAPTURE_ERRORS as error:
        if readings is not None:
            # The collector has measured both channels. Only local removal failed.
            retain_live_recording(rig, handle, out, "cleanup failed", error)
            for row in readings:
                row["cleanup_error"] = str(error)
            return readings
        out["read_error"] = (out.get("read_error", "") + " WAV: " + str(error)).strip()
        if closed:
            reset()
            closed = False
        retain_live_recording(rig, handle, out, "unread", error)
        return live_channels(out, 0, [], {"channels": []}, pre_roll)
    finally:
        if closed:
            reset()


def live_with_controls(rig, name, shimmer, capture, destinations=None, key="live"):
    """Attach each arm to the case's output rows before starting its next control."""
    if destinations is None:
        destinations = [{}, {}]
    for kind in ("normal", "unchanged", "delayed"):
        if kind != "normal":
            time.sleep(4)
        try:
            readings = released_live(rig, name if kind == "normal" else name + "-" + kind, kind, shimmer)
        except CAPTURE_ERRORS as error:
            message = str(error)
            # A failed command can leave B playing or the gate closed. Restore
            # the starting state before attempting the other independent arm.
            try:
                rig.report('rig.stop_all(); params:set("reverb_freeze", 0); rig.status()', "status")
            except CAPTURE_ERRORS as cleanup:
                message += "; resetting the arm: " + str(cleanup)
            readings = [{"read_error": message}, {"read_error": message}]
        for i, source in enumerate(readings):
            reading = dict(source, capture=capture, channel=i)
            if kind == "normal":
                destinations[i][key] = dict(reading, controls={})
            else:
                channel = destinations[i].setdefault(key, {})
                channel.setdefault("controls", {})[kind] = reading
    return [row.get(key, {}) for row in destinations]


def recover_reverb_consoles(rig, out, listeners, failed):
    """Read faults from the original logs even when their observation end is unknown."""
    out.setdefault("console_coverage", []).append({"end": None})
    out["consoles"] = [listener.path for listener in listeners]
    for listener in list(listeners):
        if listener in rig.listeners:
            try:
                listener.stop()
                rig.listeners.remove(listener)
            except CAPTURE_ERRORS + OPERATOR_INTERRUPTS as stop_error:
                failed("console stop", stop_error)
        try:
            lines, faults = rig.read_console_log(listener.path)
            out.setdefault("faults", []).extend(faults)
            relative = os.path.relpath(listener.path, rig.out)
            for issue, line in rig.unfiled_console_recurrences(relative, lines):
                try:
                    rig.recurrence(issue, line, relative)
                except CAPTURE_ERRORS + OPERATOR_INTERRUPTS as file_error:
                    failed("console recurrence " + issue, file_error)
        except CAPTURE_ERRORS + OPERATOR_INTERRUPTS as read_error:
            failed("console log " + str(listener.path), read_error)


def finish_reverb_case(rig, out, name, item, verdict, restore, cleanup_errors=()):
    active = sys.exc_info()[1]
    interrupt = active if isinstance(active, OPERATOR_INTERRUPTS) else None
    if interrupt is not None:
        out.setdefault("acquisition_errors", []).append("operator interrupted the capture")

    def failed(action, error):
        nonlocal interrupt
        if interrupt is None and isinstance(error, OPERATOR_INTERRUPTS):
            interrupt = error
        out.setdefault("acquisition_errors", []).append(action + ": " + (str(error) or type(error).__name__))

    for action, error in cleanup_errors:
        failed(action, error)
    if restore:
        try:
            end(rig, failed, out.get("parameter_snapshot"))
        except CAPTURE_ERRORS + OPERATOR_INTERRUPTS as error:
            failed("restore", error)
    listeners = rig.listeners  # quiet() may detach these handles before it returns their log readings
    try:
        out["consoles"], out["faults"] = rig.quiet(out)
    except CAPTURE_ERRORS + OPERATOR_INTERRUPTS as error:
        failed("consoles", error)
        recover_reverb_consoles(rig, out, listeners, failed)
    try:
        rig.save_json(SECTION, name, out)
        rig.verdict(item, *verdict(out), evidence="16/" + name + ".json")
    except CAPTURE_ERRORS + OPERATOR_INTERRUPTS as error:
        if interrupt is None:
            raise
        print("Could not finish %s after interruption: %s" % (name, error), file=sys.stderr)
    if interrupt is not None and interrupt is not active:
        raise interrupt


def click_proof(rig):
    """A small pair of clicks injected over a frozen tail: the click measure must find both, 1 s apart."""
    play(rig, 1)
    time.sleep(3)
    handle = rig.record_start(9, "rf-click-proof")
    time.sleep(2)
    sets(rig, reverb_freeze=1)
    time.sleep(0.5)
    stop(rig)
    time.sleep(2)
    rig.device.sc(inject_pair(CLICK_PROOF_AMP), wait=1)
    time.sleep(3)
    _, channels, summary = finish_channels(rig, handle)
    sets(rig, reverb_freeze=0)
    import sections
    out = []
    for i in range(min(2, len(channels))):
        clicks = click_times(summary, i)
        out.append({"amplitude": CLICK_PROOF_AMP, "clicks": clicks, "pair": bool(sections.pair_found(clicks or []))})
    return out


def reverb_hold(rig):
    """16.1 (see judge.reverb_hold)."""
    out = {"shimmers": {}, "right_channel": {"shimmers": {}}, "live_captures": {}}
    rows = (out, out["right_channel"])
    restore = False
    cleanup_errors = []
    try:
        rig.listen(SECTION)
        starting = begin(rig, cleanup_errors, out)
        restore = True
        out.update(starting)
        for shimmer in ("0", "1"):
            sets(rig, shimmer_reverb=shimmer)
            time.sleep(4)  # what sounded before has gone
            control = unfrozen_tail(rig, "rf-tail-s" + shimmer)
            for i, row in enumerate(rows):
                row["shimmers"][shimmer] = {"control": returned(control, i)}
            time.sleep(4)
            held = frozen_hold(rig, "rf-hold-s" + shimmer)
            for i, row in enumerate(rows):
                row["shimmers"][shimmer].update(returned(held, i))
            time.sleep(4)
            capture = uuid.uuid4().hex
            out["live_captures"][shimmer] = capture
            trials = [row["shimmers"][shimmer] for row in rows]
            live_with_controls(rig, "rf-live-s" + shimmer, int(shimmer), capture, trials)
        sets(rig, shimmer_reverb=0)
        time.sleep(4)
        proof = click_proof(rig)
        for i, row in enumerate(rows):
            row["click_proof"] = returned(proof, i)
    except CAPTURE_ERRORS as error:
        out.setdefault("acquisition_errors", []).append(str(error))
    finally:
        finish_reverb_case(rig, out, "reverb-hold", "16.1", judge.reverb_hold, restore, cleanup_errors)
    return 0


HELD_TEXTS = ('rig.goto_page("FX"); local texts; for _ = 1, 40 do local d = rig.drawing("FX", "held"); '
              'for _, t in ipairs(d.texts) do if t.text == "size" then texts = d.texts end end; '
              'if texts then break end; enc(2, 1) end; print("rig-texts " .. rig.encode_json(texts or {}))')


def size_row(texts):
    y = next((t["y"] for t in texts if t["text"] == "size"), None)
    return [t["text"] for t in texts if t["y"] == y] if y is not None else []


def size_row_texts(rig):
    reply = rig.device.lua(HELD_TEXTS, wait=10, until="rig-texts")
    for line in reply.splitlines():
        if line.startswith("rig-texts "):
            return size_row(json.loads(line[len("rig-texts "):]))


def held_shown(rig):
    """Return only texts sharing the size label's screen row in each state."""
    page = rig.device.lua_value("rig.page()")
    try:
        sets(rig, reverb_freeze=1)
        time.sleep(0.5)
        frozen = size_row_texts(rig)
        sets(rig, reverb_freeze=0)
        time.sleep(0.5)
        return {"frozen_row": frozen, "unfrozen_row": size_row_texts(rig)}
    finally:
        rig.device.lua('rig.goto_page("%s")' % page, wait=3)


# The offsets only schedule the commands. Analysis uses the observed readbacks.
STAGES = {
    "size": [(0, "frozen", 1), (0.5, "stopped", 1), (6, "size", SMALL_SIZE), (12, "frozen", 0)],
    "damp": [(0, "frozen", 1), (0.5, "stopped", 1), (4, "damp", 0.9), (8, "damp", 0.1),
             (12, "damp", DAMP), (16, "shimmer", 1), (20, "frozen", 0)],
    "size_control": [(0, "size", SIZE), (4, "size", SMALL_SIZE), (8, "stopped", 1)],
    "shimmer_control": [(0, "shimmer", 0), (4, "shimmer", 1), (8, "stopped", 1)],
}
STAGE_BASELINE = {"playing": 1, "frozen": 0, "size": SIZE, "damp": DAMP, "shimmer": 0}
STAGE_PARAMS = {"frozen": "reverb_freeze", "size": "reverb_size", "damp": "reverb_damp", "shimmer": "shimmer_reverb"}


def number(value):
    return type(value) in (float, int) and math.isfinite(value)


def ordered(pair):
    return (isinstance(pair, (list, tuple)) and len(pair) == 2 and all(number(t) for t in pair)
            and 0 <= pair[0] <= pair[1])


def matches(value, expected):
    return number(value) and abs(value - expected) <= 1e-6  # OSC float versus the requested setting


def stage_recipe(kind):
    if kind == "small_reference":
        # Same ordinary drive as unfrozen_tail: three seconds settling, then four before stop.
        return [(4, "stopped", 1)], dict(STAGE_BASELINE, size=SMALL_SIZE)
    return STAGES[kind], STAGE_BASELINE


def stage_windows(clock, kind):
    """WAV intervals guaranteed inside each applied stage for every admissible clock origin."""
    import sections
    stages, expected_baseline = stage_recipe(kind)
    first_stage = 1 if kind in ("size", "damp") else 0
    spans = [None] * (len(stages) - first_stage - 1)
    if not isinstance(clock, dict) or not number(clock.get("rate")) or clock["rate"] <= 0:
        return spans, False
    baseline = clock.get("baseline")
    if not isinstance(baseline, dict) or not all(matches(baseline.get(k), v) for k, v in expected_baseline.items()):
        return spans, False
    if not number(clock.get("duration_s")):
        return spans, False
    for key in ("opening", "closing"):
        mark = clock.get(key)
        if not isinstance(mark, (list, tuple)) or len(mark) != 2 or not all(ordered(pair) for pair in mark):
            return spans, False
        first, second = mark[0]
        if abs(second - first - 1) > sections.PLACE_TOLERANCE_S or second > clock["duration_s"]:
            return spans, False
    first, opening = clock["opening"]
    last, closing = clock["closing"]
    origin = clock_origin(first, opening, last, closing)
    events = clock.get("events")
    if not origin or first[1] >= last[0] or not isinstance(events, list) or len(events) > len(stages):
        return spans, False

    required = max(STAGE_FFT_SIZE, math.ceil(STAGE_MIN_S * clock["rate"]))
    previous_end = opening[1] + 1
    unknown = set()
    complete = len(events) == len(stages)
    for i, (event, (_, name, expected)) in enumerate(zip(events, stages)):
        if not isinstance(event, (tuple, list)) or len(event) != 3:
            return spans, False
        control, observed, bracket = event
        if control != name or not ordered(bracket):
            return spans, False
        before, after = bracket
        if (not previous_end <= before <= after <= closing[0] or before - origin[1] <= first[1]
                or after - origin[0] >= last[0]):
            return spans, False
        # Preserve a confirmed stage up to the *send* of the next command.
        # Its reply can arrive late, be missing, or report a different value.
        if i > first_stage and not unknown:
            start = previous_end - origin[0] + STAGE_SETTLE_S
            end = before - origin[1] - RELEASE_GUARD_S
            if int(end * clock["rate"]) - math.ceil(start * clock["rate"]) >= required:
                spans[i - first_stage - 1] = (start, end)
        if matches(observed, expected):
            unknown.discard(name)
        else:
            unknown.add(name)
            complete = False
        previous_end = after
    return spans, complete


def read_stage(rig, name, value):
    """Read the live reverb node or the engine's current playing state."""
    mark = "rig-stage-%s-%d " % (name, time.monotonic_ns())
    if name in ("playing", "stopped", "b_playing"):
        invert = ".not" if name == "stopped" else ""
        read = 'postln("%s" ++ Crone.engine.voiceRunning(%d)%s.binaryValue)' % (mark, 6 if name == "b_playing" else 0, invert)
    else:
        key, control = (r"e.voiceKey(6)", "gate") if name == "b_gate" else (r"\reverb", name)
        read = r"""({
            var e=Crone.engine, n=e.synths[%s], s=Crone.server, reader, control=\%s;
            if(n.notNil) {
                reader=OSCFunc({ |msg| ("%s" ++ msg[3]).postln }, '/n_set', s.addr,
                    argTemplate:[n.nodeID,control]).oneShot;
                SystemClock.sched(2,{reader.free;nil});
                s.sendMsg('/s_get',n.nodeID,control)
            } { "%sunread".postln }
        }.value)""" % (key, control, mark, mark)
    # The OSC from matron can reach the engine after the first query.
    deadline = time.monotonic() + 2
    observed = None
    while time.monotonic() < deadline:
        reply = rig.device.sc(read, wait=max(0.01, deadline - time.monotonic()), until=mark)
        for line in reply.splitlines():
            if line.startswith(mark):
                try:
                    observed = float(line[len(mark):])
                except ValueError:
                    observed = None
        if matches(observed, value):
            return observed
        time.sleep(0.05)
    return observed if number(observed) else None


SMALL_REFERENCE = {"frozen": 0, "size": SMALL_SIZE, "damp": DAMP, "shimmer": 0}


def small_reference_state(rig):
    return {key: read_stage(rig, key, value) for key, value in SMALL_REFERENCE.items()}


def placed_tail_fall(clock, kind, after):
    """The fall follows the confirmed release or stop and precedes the closing marker."""
    if not stage_windows(clock, kind)[1] or not isinstance(after, dict):
        return False
    origin = clock_origin(*clock["opening"], *clock["closing"])
    latest = clock["events"][-1][2][1] - origin[0]
    fall = after.get("fall_wav_s")
    return number(fall) and latest <= fall < clock["closing"][0][0] - RELEASE_GUARD_S


def unmarked_size_capture(out):
    """Recognize a pre-#1555 summary across the whole case before judging either output."""
    if any(key in out for key in ("small_reference_state", "large_reference", "fdn_capture",
                                  "matched_fdn", "live_captures")):
        return False
    for row in (out, out.get("right_channel")):
        size = row.get("size") if isinstance(row, dict) else None
        if not isinstance(size, dict):
            continue
        if "large_capture" in size:
            return False
        for key in ("released_after", "small_after", "large_after"):
            after = size.get(key)
            if isinstance(after, dict) and ("fall_wav_s" in after or "trace" in after):
                return False
    return True


def size_tail_placements(out):
    size = out.get("size")
    if not isinstance(size, dict):
        return False, False
    clocks = out.get("stage_clocks")
    release = placed_tail_fall(clocks.get("size") if isinstance(clocks, dict) else None,
                               "size", size.get("released_after"))
    state = out.get("small_reference_state")
    if not isinstance(state, dict):
        return release, False
    for edge in ("before", "after"):
        actual = state.get(edge)
        if not isinstance(actual, dict) or not all(matches(actual.get(k), v) for k, v in SMALL_REFERENCE.items()):
            return release, False
    return release, placed_tail_fall(state.get("clock"), "small_reference", size.get("small_after"))


def frozen_events(rig, name, kind):
    """Use two stereo marker pairs and verified commands for frozen and live size/shimmer comparisons."""
    stages, expected_baseline = stage_recipe(kind)
    started = time.monotonic()
    # The archived size take observed another 10.74 s after its -40 dB crossing.
    tail_watch = 14 if kind == "size" else 8
    handle = rig.record_start(stages[-1][0] + tail_watch + 22, name)
    time.sleep(3)
    opening = time_marker(rig)
    pre_roll = time.monotonic() - started
    time.sleep(3)  # leave the musical attack outside the marker search even with a late recorder
    play(rig, 1)
    time.sleep(3)
    baseline = {key: read_stage(rig, key, value) for key, value in expected_baseline.items()}
    start = time.monotonic()
    events = []
    for offset, control, value in stages:
        time.sleep(max(0, start + offset - time.monotonic()))
        before = time.monotonic() - started
        if control == "stopped":
            stop(rig)
        else:
            sets(rig, **{STAGE_PARAMS[control]: value})
        observed = read_stage(rig, control, value)
        events.append([control, observed, [before, time.monotonic() - started]])
    time.sleep(tail_watch)
    closing = time_marker(rig)
    rate, channels, summary = finish_channels(rig, handle)
    first, last = clock_pair(summary, pre_roll), None
    if first and opening and closing:
        expected = closing[0] - opening[0] + first[0]
        last = clock_pair(summary, expected + 2, start=expected - 1)
    clock = {"opening": [first, [t - started for t in opening] if opening else None],
             "closing": [last, [t - started for t in closing] if closing else None],
             "rate": rate, "duration_s": len(channels[0]) / rate if channels else 0, "baseline": baseline, "events": events}
    spans, _ = stage_windows(clock, kind)
    clock["windows_s"] = spans
    return {"clock": clock, "channels": [stage_channel(samples, rate, spans, first, last, kind, click_times(summary, i))
                                         for i, samples in enumerate(channels[:2])]}


def stage_channel(samples, rate, spans, first, last, kind, clicks):
    import sections
    out = {"figures": [], "clicks": None}
    for window in spans:
        if window is None:
            out["figures"].append(None)
        else:
            a, b = window
            stage = samples[math.ceil(a * rate):int(b * rate)]
            out["figures"].append(figures(stage, rate, 0, len(stage) / rate))
    if first and last:
        marks = first + last
        out["clicks"] = sum(all(abs(t - mark) > sections.PLACE_TOLERANCE_S for mark in marks) for t, _ in clicks)
        if kind in ("size", "small_reference"):
            # Acoustic fall measures decay only. Exclude the calibration impulses.
            first_frame = math.ceil((first[1] + RELEASE_GUARD_S) * rate)
            music = samples[first_frame:int((last[0] - RELEASE_GUARD_S) * rate)]
            fall = wavmeasure.fall_start(music, rate)
            if fall is not None:
                tail = wavmeasure.tail(music, rate, fall)
                tail["after_crossing"]["fall_wav_s"] = (first_frame + int(fall * rate)) / rate
                out.update(tail_s=tail_seconds(tail), cut=tail["cut"], drop_db=round(tail["max_drop_db"], 2),
                           after=tail["after_crossing"])
    return out


def stage_change(spans):
    if len(spans) == 2 and all(spans):
        first, second = spans
        return {"level_db": round(second["level_db"] - first["level_db"], 2),
                "tilt_db": round(second["tilt_db"] - first["tilt_db"], 2),
                "band_db": round(wavmeasure.band_change_db(first, second), 2)}


def reverb_moves(rig):
    """16.2 (see judge.reverb_moves)."""
    import secrets
    import reverb_twins
    import large_reference
    capture = {"capture": secrets.token_hex(16), "unit": rig.host, "commit": rig.this_run().get("commit")}
    out = {"stage_clocks": {}, "right_channel": {}, "fdn_capture": capture}
    rows = (out, out["right_channel"])
    restore = False
    cleanup_errors = []
    try:
        rig.listen(SECTION)
        starting = begin(rig, cleanup_errors, out)
        restore = True
        out.update(starting)
        time.sleep(2)
        large_reference.collect(rig, out)
        time.sleep(4)
        control = frozen_events(rig, "rm-size-control", "size_control")
        out["stage_clocks"]["size_control"] = control["clock"]
        for i, row in enumerate(rows):
            row["size"]["control_change"] = stage_change(returned(control["channels"], i).get("figures", []))
        time.sleep(4)
        out["small_reference_state"] = {"before": small_reference_state(rig)}
        taken = frozen_events(rig, "rm-tail-small", "small_reference")
        out["small_reference_state"]["clock"] = taken["clock"]
        for i, row in enumerate(rows):
            small = returned(taken["channels"], i)
            row["size"].update(small_after=small.get("after"), tail_at_small_s=small.get("tail_s"),
                               small_cut=small.get("cut"), small_drop_db=small.get("drop_db"))
        out["small_reference_state"]["after"] = small_reference_state(rig)
        sets(rig, reverb_size=SIZE)
        time.sleep(6)
        taken = frozen_events(rig, "rm-size", "size")
        out["stage_clocks"]["size"] = taken["clock"]
        for i, row in enumerate(rows):
            held = returned(taken["channels"], i)
            row["size"].update(frozen_change=stage_change(held.get("figures", [])), release_tail_s=held.get("tail_s"),
                               release_cut=held.get("cut"), release_drop_db=held.get("drop_db"),
                               released_after=held.get("after"), clicks=held.get("clicks"))
        sets(rig, reverb_size=SIZE)
        time.sleep(6)
        out["held"] = held_shown(rig)
        control = frozen_events(rig, "rm-shimmer-control", "shimmer_control")
        out["stage_clocks"]["shimmer_control"] = control["clock"]
        for i, row in enumerate(rows):
            row["shimmer_control"] = stage_change(returned(control["channels"], i).get("figures", []))
            row["shimmer"] = {"control_change": row["shimmer_control"]}
        sets(rig, shimmer_reverb=0)
        time.sleep(6)
        taken = frozen_events(rig, "rm-damp", "damp")
        out["stage_clocks"]["damp"] = taken["clock"]
        for i, row in enumerate(rows):
            held = returned(taken["channels"], i)
            stages = dict(zip(("0.5", "0.9", "0.1", "back", "shimmer"), held.get("figures", [])))
            row["damp"] = {"tilt": {k: round(stages[k]["tilt_db"], 2) for k in ("0.5", "0.9", "0.1", "back") if stages.get(k)},
                           "level": {k: round(stages[k]["level_db"], 2) for k in ("0.5", "back") if stages.get(k)},
                           "clicks": held.get("clicks")}
            row["shimmer"]["frozen_change"] = stage_change([stages.get("back"), stages.get("shimmer")])
        sets(rig, shimmer_reverb=0, reverb_damp=DAMP)
        time.sleep(6)
        live_capture = uuid.uuid4().hex
        out["live_captures"] = {"new_sound": live_capture}
        for row in rows:
            row["new_sound"] = {}
        live_with_controls(rig, "rm-new-sound", 0, live_capture, [row["new_sound"] for row in rows], "take")
        out["matched_fdn"] = reverb_twins.capture(rig, capture["capture"])
    except CAPTURE_ERRORS as error:
        out.setdefault("acquisition_errors", []).append(str(error))
    finally:
        finish_reverb_case(rig, out, "reverb-moves", "16.2", lambda data: large_reference.verdict(rig, data),
                           restore, cleanup_errors)
    return 0


def identify(rig):
    import section7
    return {"board": section7.board_model(rig), "tier": rig.device.lua_value("rig.state().performance.tier")}


def lua_action(rig, body, wait=15):
    if rig.device.lua_value("(function() " + body + " return true end)()", wait=wait) != "true":
        raise RuntimeError("device did not confirm the Lua action")


# These two files describe the active script beyond what params:write saves.
# The recovery folder stays available if matron dies or the restore readback fails.
CASE_STATE = """local S = rig.state(); local m = {page=rig.page(), fx_row=S.fx_row, scene=S.current_scene,
  scene_mark=S.scene_file.pset or false, unsaved=S.scene_file.unsaved or false, patterns=S.pattern_playing==true, voices={}, saved={}}
for i=1,7 do m.voices[i]={active=S.voices[i].active, name=S.lib.voice_presets.loaded_name(i) or false,
  locked=S.locked[i] or false, pitch_base=S.grain_pitch_base[i], pos_base=S.buf_pos_base[i]} end
for _,p in ipairs(params.params) do
  if p.id and p.save~=false and p.t~=params.tTRIGGER and p.t~=params.tSEPARATOR then m.saved[p.id]=params:get(p.id) end
end
"""

# A PSET can re-start a latched voice, but cannot reconstruct an active
# buffer write, a held note or the audio in a frozen ring. Check these
# before params:write invokes a hook or the normal quiet helper stops sound.
CASE_CAN_SAVE = """for _,id in ipairs({"delay_freeze","reverb_freeze"}) do
  assert(params:get(id)==0,"an existing frozen effect needs its tail")
end
for i=1,#S.voices do
  assert(params:get("v"..i.."_freeze")==0,"an existing voice freeze needs its ring")
  assert(#S.lib.notes.slots(i)==0,"an existing note needs its live slot")
end
for i=1,#S.buffers do assert(S.lib.record.state(i)==nil,"an existing take needs its input") end
"""

CASE_META_RESTORE = """local S=rig.state(); local m=assert(S.lib.data_files.read(folder.."/state.data"))
rig.goto_page(m.page); S.fx_row=m.fx_row; S.current_scene=m.scene
S.scene_file.pset=m.scene_mark or nil; S.scene_file.unsaved=m.unsaved
for i=1,7 do S.locked[i]=m.voices[i].locked
  if m.voices[i].pitch_base~=nil then S.grain_pitch_base[i]=m.voices[i].pitch_base end
  if m.voices[i].pos_base~=nil then S.buf_pos_base[i]=m.voices[i].pos_base end
  S.lib.voice_presets.restore_name(i,m.voices[i].name or nil)
end
redraw()
"""

# Save/restore the live side files and adjacent backups that PSET hooks or
# routing edits can write. The private directory is created exclusively.
CASE_FILES = r"""
import pathlib, re, shutil, sys
data, keep, mode = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])/'live', sys.argv[3]
def managed(folder):
    files = {}
    for p in folder.iterdir():
        if re.fullmatch(r'(?:scenes|matrix|macros|gestures|sequences)\.data(?:\.bak(?:\.[0-9]+)?)?', p.name):
            if p.is_symlink() or not p.is_file():
                raise ValueError("unexpected live side file " + str(p))
            files[p.name] = p
    return files
if mode == 'save':
    keep.mkdir()
    for name,p in managed(data).items():
        shutil.copy2(p, keep/name)
elif mode == 'remove':
    if keep.exists():
        for p in managed(keep).values():
            p.unlink()
        keep.rmdir()
    root = keep.parent
    names = {'state.data', 'state.data.part'}
    for stem in ('original', 'bypass0', 'bypass1', 'readback'):
        for suffix in ('pset', 'scenes.data', 'matrix.data', 'macros.data', 'gestures.data', 'sequences.data'):
            names.update((stem+'.'+suffix, stem+'.'+suffix+'.part'))
    for p in root.iterdir():
        if p.name in names and p.is_file():
            p.unlink()
    root.rmdir()
else:
    before, now = managed(keep), managed(data)
    for name in now.keys()-before.keys():
        now[name].unlink()
    for name,p in before.items():
        target=data/name
        if not target.exists() or target.read_bytes() != p.read_bytes():
            shutil.copy2(p,target)
"""


def case_files(rig, folder, mode):
    import norns
    import shlex
    args = ["python3", "-c", CASE_FILES, norns.home() + "/dust/data/strata", folder, mode]
    rig.device.ssh(" ".join(shlex.quote(arg) for arg in args))


def case_pset_write(folder, name):
    path = folder + "/" + name
    return ('local base=%s; params:write(base..".pset"); ' % json.dumps(path) +
            'for _,suffix in ipairs({".pset",".scenes.data",".macros.data",".matrix.data",".gestures.data",'
            '".sequences.data"}) do local f=assert(io.open(base..suffix)); assert(f:seek("end")>0); f:close() end')


def remove_case_files(rig, folder):
    import norns
    import re
    if not re.fullmatch(re.escape(norns.home()) + r"/dust/audio/strata/rig/reverb16\.[A-Za-z0-9]{8}", folder):
        raise RuntimeError("unexpected recovery folder " + folder)
    case_files(rig, folder, "remove")


def save_case_state(rig):
    import norns
    root = norns.home() + "/dust/audio/strata/rig"
    folder = rig.device.ssh("mkdir -p " + root + " && mktemp -d " + root + "/reverb16.XXXXXXXX").strip()
    rig.log("section 16 recovery folder " + folder)
    prefix = "local folder=" + json.dumps(folder) + "; "
    files_saved = False
    try:
        case_files(rig, folder, "save")
        files_saved = True
        # No matron dispatch or clock tick between the params and their PSET.
        lua_action(rig, prefix + CASE_STATE + CASE_CAN_SAVE +
                   'assert(S.lib.data_files.write(folder.."/state.data",m)); ' + case_pset_write(folder, "original"))
    except BaseException:
        if files_saved:
            try:
                # The PSET hook may already have run when its acknowledgement
                # is lost. A refused preflight has no state.data or hook changes.
                lua_action(rig, prefix + 'local state,why=rig.state().lib.data_files.read(folder.."/state.data"); '
                           'if state then ' + CASE_META_RESTORE + ' else assert(why=="missing",why) end;')
            finally:
                case_files(rig, folder, "restore")
        remove_case_files(rig, folder)
        raise
    return folder


def quiet_case(rig):
    # The ordinary QUIET wrapper stops voices before the step is called.
    # Take this case's snapshot first so its active voices can be restored.
    import late
    late.quiet_strata(rig)


def restore_case_state(rig, folder):
    prefix = "local folder=" + json.dumps(folder) + "; "
    try:
        lua_action(rig, prefix + 'rig.stop_all(); params:set("reverb_freeze",0); '
                   'for i=1,7 do params:set("v"..i.."_freeze",0) end; '
                   'params:read(folder.."/original.pset"); ' + CASE_META_RESTORE +
                   'for i=1,7 do if m.voices[i].active~=S.voices[i].active then toggle_voice(i) end end; '
                   'if (S.pattern_playing==true)~=m.patterns then pattern_toggle() end; ' +
                   # Re-serialize, undo the write hook's metadata changes and
                   # verify before returning control to the next drift tick.
                   "local wrote,write_error=pcall(function() " + case_pset_write(folder, "readback") + " end); " +
                   CASE_META_RESTORE + "assert(wrote,write_error); " + CASE_STATE +
                   'local original=assert(S.lib.data_files.read(folder.."/state.data")); '
                   'for _,v in ipairs(original.voices) do assert(v.pitch_base and v.pos_base,"missing saved drift centers") end; '
                   'for k,v in pairs(original.saved) do local now=m.saved[k]; assert(now==v or '
                   '(type(v)=="number" and type(now)=="number" and math.abs(now-v)<1e-8),"changed "..k) end; '
                   'm.saved=nil; original.saved=nil; assert(rig.encode_json(m)==rig.encode_json(original),"script state changed");')
        import shlex
        q = shlex.quote(folder)
        rig.device.ssh("cd " + q + " && for n in scenes macros matrix gestures sequences; do "
                       'cmp "original.$n.data" "readback.$n.data" || exit 1; done')
    finally:
        # Deferred live writers get to drain even when verification failed.
        time.sleep(2)
        case_files(rig, folder, "restore")


def run_case(rig, item, name, tier, measure, judge_case):
    rig.listen(SECTION)
    out = {}
    try:
        out.update(identify(rig))
        if out["tier"] == tier and (item != "16.4" or "Raspberry Pi 4" in (out.get("board") or "")):
            folder = save_case_state(rig)
            out["recovery_folder"] = folder
            try:
                quiet_case(rig)
                measure(rig, folder, out)
            finally:
                try:
                    restore_case_state(rig, folder)
                    pool = out.get("pool_observation")
                    if pool is not None and not pool_resumed(pool):
                        raise RuntimeError("pool source groups' resumption unconfirmed; inspect the server and retained PSET")
                    remove_case_files(rig, folder)
                    out["restored"] = True
                except Exception as error:
                    out.update(restored=False, restore_error=str(error))
    except Exception as error:
        out["error"] = str(error)
    out["consoles"], out["faults"] = rig.quiet(out)
    read_toggle_console(out)
    rig.save_json(SECTION, name, out)
    rig.verdict(item, *judge_case(out), evidence="16/" + name + ".json")
    return 0


def tree_counts(reply):
    """The no-controls /g_queryTree.reply: group ID, child count, then
    each child recursively, or -1 and a synthdef name for a synth."""
    from collections import Counter
    for line in reply.splitlines():
        if not line.startswith("rig-tree /g_queryTree.reply 0 "):
            continue
        words = iter(line.split()[3:])
        counts, seen = Counter(), set()

        def visit():
            node = int(next(words))
            if node < 0 or node in seen:
                raise ValueError("invalid or repeated node ID")
            seen.add(node)
            children = int(next(words))
            if children == -1:
                counts[next(words)] += 1
            elif children >= 0:
                for _ in range(children):
                    visit()
            else:
                raise ValueError("negative group size")
        try:
            visit()
            if next(words, None) is None:
                return dict(counts)
        except (ValueError, StopIteration, RecursionError):
            pass
    return None


def scoped_tree(root, raw):
    if type(root) is int and root > 0 and isinstance(raw,str) and raw.startswith("/g_queryTree.reply 0 %d " % root):
        return tree_counts("rig-tree " + raw)
    return None


def live_voice_present(tree, include_wave=True):
    counts = scoped_tree(tree.get("root"), tree.get("reply")) if isinstance(tree, dict) else None
    if counts and counts.get("strataReverbFDN") == 1:
        return int(counts.get("strataSaw", 0) > 0 or (include_wave and counts.get("strataWave", 0) > 0))


def live_tree(rig):
    token = "rig16-tree-" + uuid.uuid4().hex + " "
    code = r"""({
        var root=Crone.engine.context.xg.nodeID, reader;
        reader=OSCFunc({ |msg| ("%s"++root++" "++msg.join(" ")).postln },
            '/g_queryTree.reply', Crone.server.addr, argTemplate:[0,root]).oneShot;
        SystemClock.sched(4,{reader.free;nil});
        Crone.server.sendMsg('/g_queryTree',root,0);
    }.value)""" % token
    reply = rig.device.sc(code, wait=5, until=token)
    # A closed REPL can leave the last synth name half received.
    for line in reply.split("\n")[:-1]:
        if line.startswith(token):
            root, _, raw = line[len(token):].partition(" ")
            if root.isdigit():
                return {"root":int(root), "reply":raw.rstrip("\r")}
    return {}



def freeze_reading(rig):
    return {"lua": int(float(rig.device.lua_value('params:get("reverb_freeze")'))),
            "bypass": int(float(rig.device.lua_value('params:get("reverb_bypass")'))),
            "engine": float(rig.device.sc_value(r"Crone.engine.areaState[\effects][\controls][\reverb][\frozen]"))}


def case_levels(rig, name):
    """AC levels from both physical return channels after the initial 0.5 s."""
    rate, channels, _ = finish_channels(rig, rig.record_start(2.5, name))
    if len(channels) != 2 or min(map(len, channels)) < rate:
        raise RuntimeError("short or mono return " + name)
    levels = []
    for channel in channels:
        settled = channel[rate//2:]
        mean = math.fsum(settled) / len(settled)
        power = math.fsum((sample - mean)**2 for sample in settled) / len(settled)
        levels.append(round(wavmeasure.db(math.sqrt(power)), 2))
    return levels


def case_level(rig, name):
    return max(case_levels(rig, name))


def stereo_tails(channels, rate):
    """Measure each channel against its own sounding source. Retain a
    complete recording's still-loud ending even when there is no fall."""
    readings = []
    for samples in channels:
        fall = wavmeasure.fall_start(samples, rate)
        reading = {"seconds": len(samples) / rate,
                   "early_db": wavmeasure.passage_db(samples[rate:2*rate]),
                   "end_db": wavmeasure.passage_db(samples[-rate:]), "fall_s": fall}
        if fall is not None:
            tail = wavmeasure.tail(samples, rate, fall)
            reading.update(tail_s=tail_seconds(tail), cut=tail["cut"], after=tail["after_crossing"])
        readings.append(reading)
    return readings


def start_case_audio(rig):
    # The snapshot owns restoration; avoid overwriting section 4's keep.
    stop(rig)
    sets(rig, reverb_freeze=0, reverb_bypass=0, delay_mix=0, reverb_mix=1, shimmer_reverb=0,
         shimmer_delay=0, filter_mix=0, drift_amount=0, reverb_size=SIZE, reverb_damp=DAMP)
    section4.voice_plain(rig, voice=1, source=1, type=TYPE_SAW, freq=A_HZ, dry=0, delay_send=0, reverb_send=1)


def held_sound(rig, name):
    sets(rig, reverb_freeze=0, reverb_bypass=0)
    play(rig, 1)
    time.sleep(3)
    sets(rig, reverb_freeze=1)
    time.sleep(.4)
    stop(rig)
    time.sleep(.6)
    return freeze_reading(rig), case_level(rig, name)


TOGGLE_WATCH = r"""(
~strataRig16Watch = List.new(180);
~strataRig16Routine = fork {
    var last = 0;
    180.do {
        var f = Crone.engine.areaState[\effects][\controls][\reverb][\frozen].asInteger;
        if (f != last) { ~strataRig16Watch.add([Main.elapsedTime, f]); last = f }; 0.025.wait
    }
}; "rig16-watch %s".postln;
)"""
# The closing marker acknowledges the watched engine state. A REPL call
# arriving after the Lua clock ended is insufficient on its own.
TOGGLE_CLOSE = r"""(
var done = {
    var seen = ~strataRig16Watch;
    seen.notNil and: {seen.size == 10} and: {
        seen.every({ |event, i| event[1] == ((i+1) % 2) })
    } and: {Crone.engine.areaState[\effects][\controls][\reverb][\frozen] == 0}
};
fork {
    var deadline = Main.elapsedTime + 2;
    while {done.value.not and: {Main.elapsedTime < deadline}} {0.025.wait};
    if (done.value) {"rig16-engine-released TOKEN".postln} {"rig16-engine-incomplete TOKEN".postln}
};
)"""
# Matron prints expression results. Start the clock as a statement so its handle stays local.
TOGGLES = """local _ = clock.run(function()
  local events={}; local started=util.time()
  print("rig16-begin TOKEN")
  for i=1,10 do
    params:set("reverb_freeze",i%2); events[i]={util.time()-started,params:get("reverb_freeze")}
    if i==9 then rig.stop_all() end
    if i<10 then clock.sleep(0.2) end
  end
  print("rig16-end TOKEN"); print("rig16-toggles "..rig.encode_json(events))
end)"""


TOGGLE_SETTINGS = {"size": SIZE, "damp": DAMP, "shimmer": 0, "frozen": 0}


def toggle_readbacks(rig, expected):
    observed = {}
    for control, value in expected.items():
        try:
            observed[control] = read_stage(rig, control, value)
        except CAPTURE_ERRORS:
            observed[control] = None
    return observed


# Query the actual voice, mix and effects nodes. The OSC responder is bounded
# even when a node vanishes before it answers. Each reply names its take edge.
TOGGLE_DRIVE = r"""(
var e=Crone.engine, server=e.context.server, mark="%s", pending=Dictionary.new, observer, read;
var state={ |key, value| (mark ++ " " ++ key ++ " " ++ value).postln };
read={ |key, node, controls|
    if (node.isNil) { state.(key, "absent") } {
        pending[node.nodeID]=[key, node.defName, controls];
        server.sendMsg(*(['/s_get', node.nodeID] ++ controls));
    }
};
observer=OSCFunc({ |msg|
    var row=pending[msg[1]];
    if (row.notNil and: { msg[2,4..] == row[2] }) {
        state.(row[0], ([row[1]] ++ msg[3,5..]).join(" "));
        pending.removeAt(msg[1]);
    }
}, '/n_set', server.addr);
state.("running", 7.collect({ |i| e.voiceRunning(i).binaryValue }).join(""));
state.("source", e.grainSource[0]);
state.("extra", e.extraNoteRecords.count({ |r| r[\synth].notNil or: { r[\cutting].notNil } }));
read.("voice", e.synths[e.voiceKey(0)], #[gate, freq]);
read.("stage", e.synths[e.voiceMixKey(0)], #[voiceMute, dry, delaySend, reverbSend]);
read.("reverb", e.synths[\reverb], #[mix]);
read.("delay", e.synths[\delay], #[mix]);
SystemClock.sched(1, { observer.free; (mark ++ " done").postln; nil });
)"""


def toggle_drive(rig):
    mark = "rig16-drive-" + uuid.uuid4().hex
    done = mark + " done"
    try:
        lines = rig.device.sc(TOGGLE_DRIVE % mark, wait=4, until=done).splitlines()
        rows = {}
        for line in lines:
            if line.startswith(mark + " ") and line != done:
                key, *values = line[len(mark) + 1:].split()
                if key in rows:
                    return {}
                if key == "running":
                    rows[key] = values[0]
                elif key in ("extra", "source"):
                    rows[key] = int(values[0])
                else:
                    rows[key] = [values[0], *map(float, values[1:])]
        return rows if done in lines else {}
    except (CAPTURE_ERRORS + (IndexError,)):
        return {}


def run_toggle_sequence(rig, out, capture):
    token = out["console_token"]
    start_marker = "rig16-watch " + token
    try:
        ready = rig.device.sc(TOGGLE_WATCH % token, wait=4, until=start_marker)
        if not any(line.strip() == start_marker for line in ready.splitlines()):
            raise RuntimeError("engine toggle watcher did not start")
        before = time.monotonic()
        reply = rig.device.lua(TOGGLES.replace("TOKEN",token), wait=6, until="rig16-toggles ")
        for line in reply.splitlines():
            if line.startswith("rig16-toggles "):
                out["events"] = json.loads(line[len("rig16-toggles "):])
        rig.device.sc(TOGGLE_CLOSE.replace("TOKEN", token), wait=4, until="rig16-engine-")
        capture["applied"] = toggle_readbacks(rig, {"frozen": 0, "stopped": 1})
        capture["action_s"] = [before, time.monotonic()]
        time.sleep(.25)
        raw = rig.device.sc_value('~strataRig16Watch.collect({ |p| p.join(",") }).asArray.join(";")')
        out["engine_events"] = [[float(t), int(f)] for t, f in (entry.split(",") for entry in raw.split(";") if entry)]
        out["end"] = freeze_reading(rig)
    finally:
        rig.device.sc('~strataRig16Routine !? { ~strataRig16Routine.stop }; '
                      '~strataRig16Routine=nil; ~strataRig16Watch=nil; "rig16-removed".postln',
                      wait=4, until="rig16-removed")


def toggle_tail_take(rig, out, capture, leg, wav, seconds):
    try:
        completed = _toggle_tail_take(rig, out, capture, leg, wav, seconds)
    except BaseException as error:
        capture["error"] = str(error) or type(error).__name__
        try:
            rig.save_json(SECTION, wav + "-" + capture["id"] + "-fault", capture)
        except BaseException as secondary:
            print("Could not publish transition recorder fault:", secondary, file=sys.stderr)
        raise
    if completed is None:
        rig.save_json(SECTION, wav + "-" + capture["id"] + "-fault", capture)
    return completed


def _toggle_tail_take(rig, out, capture, leg, wav, seconds):
    play(rig, 1)
    time.sleep(3)
    capture["before"] = toggle_readbacks(rig, dict(TOGGLE_SETTINGS, playing=1))
    capture["drive_before"] = toggle_drive(rig)
    with toggle_frames.observe(rig, capture) as port:
        started = time.monotonic()
        import rig as rig_driver
        ports = [*rig_driver.ENGINE_OUT, port] if port else list(rig_driver.ENGINE_OUT)
        if wav == "rm-tail":
            capture["ports"] = ports
        if port:
            handle = rig.record_start(seconds, wav, ports=ports, raw_capture=capture)
        else:
            handle = rig.record_start(seconds, wav, raw_capture=capture)
        try:
            if leg == "released":
                time.sleep(3)
                run_toggle_sequence(rig, out, capture)
            else:
                time.sleep(4)
                before = time.monotonic()
                stop(rig)
                capture["applied"] = toggle_readbacks(rig, {"stopped": 1, "frozen": 0})
                capture["action_s"] = [before, time.monotonic()]
        except BaseException:
            # Wait for the finite writer, retaining the original action failure.
            try:
                capture["returncode"] = handle["process"].wait(timeout=seconds + 60)
            except BaseException as cleanup:
                capture["wait_error"] = str(cleanup)
            raise
        capture["returncode"] = handle["process"].wait(timeout=seconds + 60)
        capture["recorder_s"] = [started, time.monotonic()]
    capture["after"] = toggle_readbacks(rig, dict(TOGGLE_SETTINGS, stopped=1))
    capture["drive_after"] = toggle_drive(rig)
    handle["keep_raw"] = True
    rate, channels, summary = finish_toggle_channels(rig, handle) if port else finish_channels(rig, handle)
    if port:
        capture["frame_clock"]["marker"] = (toggle_frames.marker_blocks(channels[2],capture["id"])
                                             if len(channels) == 3 else None)
    music = channels[:2]
    capture["rate"] = rate
    capture["frames"] = len(music[0]) if len(music) == 2 and len(music[0]) == len(music[1]) else None
    out[leg + "_channels"] = [dict(row, capture=capture["id"], channel=i)
                              for i, row in enumerate(stereo_tails(music, rate))]
    if leg == "released":
        out["clicks"] = section4.clicks_of(summary)
    if (port and capture["returncode"] == 0 and capture.get("raw", {}).get("returncode", 0) == 0
            and capture["frames"] == seconds * rate and toggle_frames.recorded_origin(capture) is not None):
        return handle["fetched_wav"]


def finish_toggle_channels(rig, handle):
    path, _ = rig.record_finish(handle, SECTION, keep=True, analyze=False)
    # The remote copy is already gone. Keep the fetched file until all the
    # stereo and marker evidence has been measured and the case has published.
    handle["fetched_wav"] = path
    rate, channels = wavmeasure.read_wav(path)
    summary = wavmeasure.analyze(channels[:2], rate)
    summary["started"] = handle["started"]
    rig.save_json(SECTION, handle["name"], summary)
    return rate, channels, summary


def toggle_case(rig, out=None, completed_wavs=None):
    import secrets
    if out is None:
        out = {}
    out["console_token"] = secrets.token_hex(8)
    for leg, wav, seconds in (("reference", "rt-normal", 10), ("released", "rt-toggles", 12)):
        if leg == "released":
            time.sleep(4)
        capture = {"id": uuid.uuid4().hex, "case": out["console_token"], "wav": wav + ".wav"}
        out[leg + "_capture"] = capture
        try:
            saved = toggle_tail_take(rig, out, capture, leg, wav, seconds)
            if saved and completed_wavs is not None:
                witness = capture.get("raw", {}).get("local_owner")
                completed_wavs.append((saved, os.stat(saved, follow_symlinks=False), witness))
        except CAPTURE_ERRORS as error:
            capture["error"] = str(error)
            if leg == "reference":
                # A recorder can fail after play but before the ordinary stop.
                stop(rig)
                sets(rig, reverb_freeze=0, reverb_bypass=0)
                capture["reset"] = toggle_readbacks(rig, {"stopped": 1, "frozen": 0})
                if capture["reset"] != {"stopped": 1, "frozen": 0}:
                    out["released_capture"] = {"error": "source stop or reverb reset unconfirmed"}
                    break
    return out


# Observe a real, existing norns MIDI mapping without creating one. Forward
# the CC to its original port method and remove the observer even on an error.
FEEDBACK = """(function()
  local m=norns.pmap and norns.pmap.data.reverb_freeze
  local port=m and midi.vports[m.dev]; local observed=m and m.echo and m.in_lo==0 and
    m.out_lo==0 and m.out_hi==1 and type(port)=="table" and type(port.cc)=="function"
  local values={}; local original,own
  if observed then
    original,own=port.cc,rawget(port,"cc")
    port.cc=function(self,cc,val,ch,...)
      if cc==m.cc and ch==m.ch then values[#values+1]=val end
      return original(self,cc,val,ch,...)
    end
  end
  local ok,err=pcall(function() %s end)
  if observed then port.cc=own end
  assert(ok,err)
  return rig.encode_json({observed=not not observed,values=values,dev=m and m.dev,
    cc=m and m.cc,ch=m and m.ch})
end)()"""


def feedback_action(rig, action):
    return json.loads(rig.device.lua_value(FEEDBACK % action))


def toggle_console(matron, sclang, token):
    """The matron markers enclose only the ten changes. Check the
    independent sclang listener covers the same host-clock interval."""
    def interval(lines, start, stop):
        events, begin, end = [], None, None
        complete = True
        for line in lines:
            stamp, _, body = line.rstrip("\r\n").partition(" ")
            try:
                ts = float(stamp)
            except ValueError:
                if begin is not None and end is None:
                    complete = False
                continue
            body = body.strip()
            if body == start:
                if begin is not None:
                    complete = False
                begin = ts
            elif body == stop:
                if begin is None or end is not None or ts < begin:
                    complete = False
                end = ts
            elif begin is not None and end is None:
                if body.startswith("rig-console:"):
                    complete = False
                elif body and body != "<ok>":
                    events.append((ts, body))
        return begin, end, events, complete and begin is not None and end is not None

    begin,end,lua,has_lua = interval(matron, "rig16-begin " + token, "rig16-end " + token)
    first,last,sc,has_sc = interval(sclang, "rig16-watch " + token, "rig16-engine-released " + token)
    events = []
    if begin is not None and end is not None:
        events.extend(("matron", ts, line) for ts,line in lua)
    if begin is not None and first is not None and last is not None:
        events.extend(("sclang", ts, line) for ts,line in sc if begin <= ts <= last)
    covered = bool(has_lua and has_sc and first <= begin <= end <= last)
    return {"complete":covered, "start":begin, "end":end, "engine_end":last, "unexpected_count":len(events),
            "unexpected":events[:20]}


def read_toggle_console(out):
    toggles = out.get("toggles") or {}
    token = toggles.get("console_token")
    if not token:
        return
    streams = {}
    for path in out["consoles"]:
        name = os.path.basename(path).split("-", 1)[0]
        if name in ("matron", "sclang"):
            try:
                with open(path, encoding="utf-8", errors="replace") as stream:
                    streams[name] = stream.readlines()
            except OSError:
                streams[name] = []
    toggles["console"] = toggle_console(streams.get("matron", ()), streams.get("sclang", ()), token)


def measure_transitions(rig, folder, out, completed_wavs=None):
    start_case_audio(rig)
    # Use private absolute paths: ParamSet executes the real save/read hooks
    # and writes all side files beside each PSET without reserving a user number.
    for b in (0, 1):
        sets(rig, reverb_bypass=b)
        lua_action(rig, case_pset_write(folder, "bypass%d" % b))
    before, level = held_sound(rig, "rt-before-bypass")
    out["feedback"] = feedback_action(rig, 'params:set("reverb_bypass",1)')
    time.sleep(.5)
    bypassed = freeze_reading(rig)
    sets(rig, reverb_bypass=0)
    time.sleep(.5)
    out["lift"] = {"before": before, "held_db": level, "bypassed": bypassed, "after": freeze_reading(rig),
                   "lifted_db": case_level(rig, "rt-lift")}
    play(rig, 1)
    time.sleep(1)
    out["lift"]["recovered_db"] = case_level(rig, "rt-live-after-lift")
    stop(rig)
    out["psets"] = []
    for b in (0, 1):
        read = {"bypass": b}
        read["before"], read["before_db"] = held_sound(rig, "rt-before-pset%d" % b)
        path = folder + "/bypass%d.pset" % b
        lua_action(rig, "params:read(%s);" % json.dumps(path))
        time.sleep(.6)
        read.update(after=freeze_reading(rig), after_db=case_level(rig, "rt-after-pset%d" % b))
        out["psets"].append(read)
        sets(rig, reverb_freeze=0, reverb_bypass=0)
        time.sleep(3)
    out["toggles"] = {}
    toggle_case(rig, out["toggles"], completed_wavs)


def reverb_transitions(rig):
    completed_wavs = []
    def measure(device, folder, out):
        measure_transitions(device, folder, out, completed_wavs)
    result = run_case(rig, "16.3", "reverb-transitions", "high", measure, judge.reverb_transitions)
    if not os.environ.get("RIG_KEEP_WAVS"):
        for path, acquired, witness in completed_wavs:
            try:
                current = os.stat(path, follow_symlinks=False)
            except FileNotFoundError:
                continue
            if os.path.samestat(acquired, current) and current.st_ctime_ns == acquired.st_ctime_ns:
                if witness:
                    alias = os.path.join(os.path.dirname(path), witness)
                    if os.path.islink(alias) or not os.path.isfile(alias) or not os.path.samefile(path, alias):
                        continue
                    os.remove(alias)
                os.remove(path)
    return result


# The selected row is identified by the script's own row record. The text
# comes from screen calls on the selected label's baseline, so a delay row
# or a second unavailable control cannot serve as evidence.
STANDARD_ROW = """(function()
  local S=rig.state(); rig.goto_page("FX")
  for i=1,2*#S.FX_PAGE.rows do
    local r=S.FX_PAGE.rows[S.fx_row]
    if r and r.effect=="reverb" and r.hold=="freeze" then
      local d=rig.drawing("FX","reverb-standard"); local y
      for _,t in ipairs(d.texts) do
        if t.text=="freeze" and t.level==S.FX_PAGE.selected_level then y=t.y end
      end
      local row={}; for _,t in ipairs(d.texts) do if y and t.y==y then row[#row+1]=t.text end end
      return rig.encode_json({selected={r.effect,r.hold}, row=row})
    end
    enc(2,1)
  end
  return "{}"
end)()"""


def measure_standard(rig, folder, out):
    start_case_audio(rig)
    sets(rig, reverb_mix=0)
    play(rig, 1)
    time.sleep(2)
    levels = out["return_ac_db"] = {"off": case_levels(rig, "rs-off")}
    sets(rig, reverb_mix=1)
    time.sleep(3)
    levels["before"] = case_levels(rig, "rs-before")
    out["before"] = freeze_reading(rig)
    out["feedback"] = feedback_action(rig, 'params:set("reverb_freeze",1)')
    time.sleep(.3)
    out["param"] = freeze_reading(rig)
    levels["param"] = case_levels(rig, "rs-param")
    # Start the walk at the top; FX's encoder clamps at its last row.
    lua_action(rig, 'rig.goto_page("FX"); for i=1,#rig.state().FX_PAGE.rows do enc(2,-1) end;')
    out.update(json.loads(rig.device.lua_value(STANDARD_ROW)))
    if out.get("selected") == ["reverb", "freeze"]:
        lua_action(rig, "rig.alt_press(3);")
        time.sleep(.3)
        out["after_alt"] = freeze_reading(rig)
        levels["alt"] = case_levels(rig, "rs-alt")


def reverb_standard(rig):
    return run_case(rig, "16.5", "reverb-standard", "standard", measure_standard, judge.reverb_standard)


CPU_SETUP = """local S=rig.state(); rig.stop_all()
for n=1,6 do params:set("strata_lfo"..n,0) end
for k=1,16 do params:set("matrix_"..k,0) end
params:set("scatter",0); params:set("delay_bypass",0); params:set("reverb_bypass",0)
params:set("shimmer_reverb",0); params:set("shimmer_delay",0); params:set("reverb_mix",1)
for v=1,7 do local p="v"..v.."_"; S.locked[v]=false
  local t=params:lookup_param(p.."type"); local karplus
  for i,name in ipairs(t.options) do if name=="karplus" then karplus=i end end
  params:set(p.."type",assert(karplus)); params:set(p.."source",1)
  params:set(p.."grain_size",0.5); params:set(p.."grain_density",100)
  params:set(p.."mute",0); params:set(p.."amp",0.2); params:set(p.."reverb_send",1); params:set(p.."dry",0)
end
"""

POOL_SETUP = """local S=rig.state()
params:set("shimmer_delay",1); params:set("shimmer_reverb",1)
for v=1,7 do params:set("v"..v.."_env_loop",2); params:set("v"..v.."_freeze_mode",2) end
for n=1,6 do local p="strata_lfo"..n
  assert(S.lib.matrix.set_home(n,"v"..n.."_grain_pitch")); params:set(p.."_mode",1)
  params:set(p.."_depth",10); params:set(p.."_rate",20); params:set(p.."_shape",8); params:set(p,1)
end
for k=1,16 do local v=1+(k-1)%7
  assert(S.lib.matrix.set_routing(k,"env"..v,"v"..v.."_grain_pitch"))
  params:set("matrix_"..k.."_depth",10); params:set("matrix_"..k,1)
end
for _,key in ipairs({"pitch","pos","size","cutoff","amp"}) do params:set("scatter_"..key,1) end
params:set("scatter_depth",20); params:set("scatter",1)
"""

# A reply is a single, simultaneous server tree. Keep its individual node
# counts (no controls in the reply), never maxima pulled from different trees.
POOL_NODES = ("strataKarplus", "strataGrainBuf", "strataGrainRing", "strataRingWriteSpectral",
              "strataEnvelope", "strataScatter", "strataVoiceMix", "strataReverbFDN",
              "strataFastLfo", "strataDelay", "strataOutRingWrite")
def pool_resumed(observation):
    """Retirement needs the release after the device watchdog and a finished observer."""
    return all(observation.get(k) is True for k in ("resume_ack", "groups_resumed", "final_resume_ack", "done"))


def pool_trees(rig):
    """Keep the held tree for diagnosis and the running tree for the allocator check."""
    token = uuid.uuid4().hex
    ready, done = "rig16-pool-ready-" + token, "rig16-pool-done-" + token
    with open(os.path.join(os.path.dirname(__file__), "reverb-pool.scd"), encoding="utf-8") as source:
        observer = source.read()
    start = ('(if(~strataRig16Pool.notNil and: {~strataRig16Pool[\\done] != true}) '
             '{Error("pool observer already active").throw}; ~strataRig16Pool=(' + observer +
             ').value(Crone.engine,Crone.server,' + json.dumps(token) + '))')
    out = {"switch_confirmed": False}
    try:
        reply = rig.device.sc(start, wait=2, until=ready)
        if ready in reply.splitlines():
            mark = "rig16-switch-" + token
            switch = ('clock.run(function() local function now() local f=assert(io.open("/proc/uptime")); '
                      'local t=assert(f:read("*n")); f:close(); return t end; '
                      'local function source(buf) for v=1,7 do local id="v"..v.."_source"; '
                      'local value=buf and v+1 or 1; params:set(id,value); assert(params:get(id)==value) end end; '
                      'source(true); local first=now(); clock.sleep(0.2); local second=now(); source(false); '
                      'for v=1,7 do local id="v"..v.."_freeze"; params:set(id,1); assert(params:get(id)==1) end; '
                      'print(%s.." "..first.." "..second) end)' % json.dumps(mark))
            reply = rig.device.lua(switch, wait=3, until=mark+" ")
            for line in reply.splitlines():
                if line.startswith(mark+" "):
                    out["switch_times"] = [float(t) for t in line.split()[1:]]
                    out["switch_confirmed"] = len(out["switch_times"]) == 2
                    break
    except Exception as error:
        out["switch_error"] = str(error)
    finally:
        # Get the result even when the switch failed, and wait for restoration.
        fetch = r"""({
            var s=~strataRig16Pool, until=Main.elapsedTime+7;
            if(s.notNil and: {s[\tag]==%s}) {
                if(%s) {s[\cancel]=true};
                while {s[\done]!=true and: {Main.elapsedTime<until}} {0.02.wait};
                [\root,\pause_ack,\resume_ack,\groups_resumed,\final_resume_ack,\done,\error].do { |k| ("%s "++k++" "++s[k]).postln };
                [\held,\running].do { |k| s[k] !? { |msg| ("%s "++k++" "++msg.join(" ")).postln } };
                if(s[\done]==true) {~strataRig16Pool=nil};
            };
            "%s".postln
        }.fork(SystemClock))""" % (json.dumps(token), "false" if out["switch_confirmed"] else "true", token, token, done)
        reply = rig.device.sc(fetch, wait=9, until=done)
        for line in reply.splitlines():
            if line.startswith(token + " "):
                _, key, value = line.split(" ", 2)
                if key in ("pause_ack", "resume_ack", "groups_resumed", "final_resume_ack", "done"):
                    out[key] = value == "true"
                elif key == "root" and value.isdigit():
                    out[key] = int(value)
                elif key in ("held", "running") or key == "error" and value != "nil":
                    out[key] = value
    return out


def memory_status(rig):
    # SC 3.13 predates Server:rtMemoryStatus. Never simulate a free-memory
    # reading by consuming the hardware server's remaining RT allocation.
    code = r"""if (Crone.server.respondsTo(\rtMemoryStatus)) {
        Crone.server.rtMemoryStatus({ |free, largest|
            ("rig16-memory " ++ free ++ " " ++ largest).postln
        })
    } {"rig16-memory unavailable".postln}"""
    reply = rig.device.sc(code, wait=4, until="rig16-memory ")
    for line in reply.splitlines():
        if line.startswith("rig16-memory "):
            words = line.split()[1:]
            if len(words) == 2 and all(w.isdigit() for w in words):
                return {"free_bytes": int(words[0]), "largest_chunk_bytes": int(words[1])}
    return None


def sample_window(rig, *, readings=True, seconds=20):
    """One device-local window. Edge-only diagnostic trials skip intermediate reads."""
    import norns
    if type(seconds) is not int or not 1 <= seconds <= 60:
        raise ValueError("CPU window must be 1 to 60 seconds")
    identity = rig.device.ssh('set -- $(pgrep -x scsynth); test "$#" = 1 && echo "$1 $(getconf CLK_TCK)"')
    pid, ticks = map(int, identity.split())
    if min(pid, ticks) < 1:
        raise ValueError("invalid scsynth PID or clock tick frequency")
    with open(os.path.join(os.path.dirname(__file__), "reverb-cpu.lua"), encoding="utf-8") as source:
        body = source.read()
    mark = "rig16-cpu-" + uuid.uuid4().hex + " "
    code = "local observe=(function() " + body + "\nend)(); observe(%d,%d,%d,%s,%s)" % (
        pid, ticks, seconds, "true" if readings else "false", json.dumps(mark))
    reply = rig.device.lua(code, wait=seconds+8, until=mark)
    return json.loads(norns.value_after(reply, mark, "device-local CPU window"))


def measure_cost(rig, folder, out):
    lua_action(rig, CPU_SETUP)
    for voice in range(1, 8):
        play(rig, voice)
        time.sleep(.2)
    out["windows"] = []
    for frozen in (0, 1, 1, 0, 0, 1):
        sets(rig, reverb_freeze=frozen)
        time.sleep(.6)
        case = {"frozen": frozen, "before": freeze_reading(rig), "graph_before": live_tree(rig), "samples": []}
        out["windows"].append(case)
        case.update(sample_window(rig))
        case.update(after=freeze_reading(rig), graph_after=live_tree(rig))
    out["rt_pool_kb"] = int(rig.device.sc_value("Crone.server.options.memSize"))
    lua_action(rig, POOL_SETUP)
    # A route's node may exist before a voice has fired its envelope.
    # Send the same real action retrigger the controls use after routing.
    time.sleep(1)
    lua_action(rig, 'for v=1,7 do rig.state().lib.io_actions.retrigger(v,0.7) end;')
    out["pool_state"] = freeze_reading(rig)
    controls = r"Crone.engine.areaState[\effects][\controls]"
    out["shimmers"] = [float(rig.device.sc_value(controls + "[%s]" % effect + r"[\shimmer]"))
                       for effect in (r"\delay", r"\reverb")]
    out["scatter_channels"] = int(rig.device.sc_value(
        r"Crone.engine.areaState[\modulation][\scatter][\gains].count({ |gain| gain > 0 })"))
    out["memory_before_switch"] = memory_status(rig)
    out["pool_observation"] = {}  # retain recovery on a lost observer acknowledgement
    out["pool_observation"] = pool_trees(rig)
    out["memory_after_switch"] = memory_status(rig)


def reverb_cost(rig):
    return run_case(rig, "16.4", "reverb-cost", "high", measure_cost, judge.reverb_cost)
