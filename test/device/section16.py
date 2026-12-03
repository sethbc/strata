"""Section 16 of #6 (the high tier's reverb freeze), by ear (`step
reverb_hold`, 16.1, and `reverb_moves`, 16.2): voice 1 a saw at 220 Hz
(sound A) and voice 7 a saw at 990 Hz (sound B, between A's harmonics),
each with its dry level at 0 and only its reverb send, so Strata's output
is the reverb's return alone; the other voices muted, the scene tour and
the patterns stopped. A recorded click pair places the live take's commands
on the audio clock. Silent releases are located by their level falling. Voices 1
and 7's params, every mute and the globals set are kept in `rig_kept4`
(section4's keep) and put back, the freeze released first."""
import json
import os
import time

import judge
import section4
import wavmeasure

SECTION = "16"
GLOBALS = section4.GLOBALS + ("reverb_damp", "reverb_freeze")
TYPE_SAW = 11
A_HZ, B_HZ = 220.0, 990.0
B_BAND = (970.0, 1010.0)  # B's fundamental; A's harmonics are 880 and 1100 Hz
SIZE, DAMP, SMALL_SIZE = 0.8, 0.5, 0.3
HOLD_S = 60.0  # 16.1: frozen for a minute
CLICK_PROOF_AMP = 0.05  # the injected pair's scale: about 7 dB over the frozen tail's RMS (-33 dB)
LIVE_STEP_S = 0.5  # the windows read for the return to the live reverb
LIVE_REF_S = (5.0, 8.0)  # the live reverb's reference: this long after the commanded release
STOP_GUARD_S = 2.0  # the hold judged from this long after the freeze (the sound stops 0.5 s after it)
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


def begin(rig):
    reply = rig.device.lua(section4.KEEP % ", ".join('["%s"] = true' % g for g in GLOBALS), wait=5, until="rig-kept")
    if "rig-kept" not in reply:
        raise RuntimeError("the params were not kept: %r" % reply[-200:])
    rig.report('rig.stop_all(); params:set("reverb_freeze", 0); for v = 2, 7 do params:set("v" .. v .. "_mute", 1) end; '
               'params:set("drift_amount", 0); params:set("filter_mix", 0); params:set("shimmer_delay", 0); '
               'params:set("shimmer_reverb", 0); params:set("delay_mix", 0); params:set("reverb_bypass", 0); '
               'params:set("reverb_mix", 1); params:set("reverb_size", %g); params:set("reverb_damp", %g); '
               'rig.status()' % (SIZE, DAMP), "status")
    # B first: voice_plain stops every voice
    section4.voice_plain(rig, voice=7, source=1, type=TYPE_SAW, freq=B_HZ, dry=0, delay_send=0, reverb_send=1)
    section4.voice_plain(rig, voice=1, source=1, type=TYPE_SAW, freq=A_HZ, dry=0, delay_send=0, reverb_send=1)
    out = {"voices": {str(v): {key: rig.device.lua_value('params:string("v%d_%s")' % (v, key))
                               for key in ("type", "freq", "source", "dry", "reverb_send", "mute")} for v in (1, 7)},
           "tier": rig.device.lua_value("rig.state().performance.tier")}
    return out


def end(rig):
    rig.report('params:set("reverb_freeze", 0); rig.stop_all(); rig.status()', "status")
    time.sleep(0.5)
    rig.device.lua(section4.PUT_BACK, wait=10, until="rig-put")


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


def finish(rig, handle):
    """A take fetched, read and summarized: (rate, first channel, summary)."""
    local, summary = rig.record_finish(handle, SECTION, keep=True)
    rate, channels = wavmeasure.read_wav(local)
    if not os.environ.get("RIG_KEEP_WAVS"):
        os.remove(local)
    return rate, channels[0], summary


def figures(samples, rate, start_s, end_s):
    return wavmeasure.span_figures(samples, rate, start_s, end_s, extra=B_BAND)


def rounded(value, digits=2):
    if isinstance(value, dict):
        return {k: rounded(v, digits) for k, v in value.items() if k != "bands_db"}
    if isinstance(value, float):
        return round(value, digits)
    return value


def tail_seconds(measure):
    return round(measure["seconds_to_minus_40_db"], 3) if measure["reached"] else None


def unfrozen_tail(rig, name):
    """A plays into the reverb, then stops: the tail's seconds to -40 dB
    and its trend over its first 1.5 s (the hold measure's proof)."""
    play(rig, 1)
    time.sleep(3)
    handle = rig.record_start(10, name)
    time.sleep(4)
    stop(rig)
    rate, samples, _ = finish(rig, handle)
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
    rate, samples, summary = finish(rig, handle)
    out = {"clicks": section4.clicks_of(summary), "held_s": round(released_at - frozen_at, 2)}
    fall = wavmeasure.fall_start(samples, rate)
    if fall is None:
        return dict(out, release_tail_s=None)
    start = fall - (released_at - frozen_at) + STOP_GUARD_S
    trend = wavmeasure.hold_trend(samples[int(max(0, start) * rate):int((fall - RELEASE_GUARD_S) * rate)], rate)
    tail = wavmeasure.tail(samples, rate, fall)
    return dict(out, fall_s=round(fall, 3), hold=rounded(trend), release_tail_s=tail_seconds(tail),
                release_cut=tail["cut"])


def clock_pair(summary, limit, start=0):
    """The same one-second calibration pair on both channels in the selected span."""
    import sections
    channels = summary["channels"][:2]
    pairs = [sections.pair_found([click for click in c["clicks"] if start <= click[0] <= limit]) for c in channels]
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
    weak = [t for t, level in opened if level < live_floor - judge.LIVE_CLOSE_DB]
    return {"window_s": size / rate, "hop_s": size / (2 * rate), "frozen_peak_s": strongest,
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


def released_live(rig, name):
    """Bracket the device commands on a clock tied to both ends of the
    recording by a pair of clicks. B keeps playing until the take ends."""
    started = time.monotonic()
    handle = rig.record_start(38, name)
    time.sleep(3)
    opening = time_marker(rig)
    time.sleep(0.5)
    pre_roll = time.monotonic() - started
    play(rig, 1)
    time.sleep(3)
    sets(rig, reverb_freeze=1)
    time.sleep(0.5)
    stop(rig)
    time.sleep(3)
    b_start = time.monotonic()
    play(rig, 7)
    b_end = time.monotonic()
    time.sleep(5)
    release_start = time.monotonic()
    sets(rig, reverb_freeze=0)
    release_end = time.monotonic()
    time.sleep(LIVE_REF_S[1] + 2)
    closing = time_marker(rig)
    rate, samples, summary = finish(rig, handle)
    stop(rig)
    first = clock_pair(summary, pre_roll)
    out = {"clock_pair_s": first}
    if not first or not opening or not closing:
        return out
    # Initially place the closing marker with the opening clock, and allow
    # a second either side in which to find it. Its timing must then agree.
    expected = closing[0] - opening[0] + first[0]
    last = clock_pair(summary, expected + 2, start=expected - 1)
    out["closing_pair_s"] = last
    if not last:
        return out
    origins = clock_origin(first, opening, last, closing)
    out["command_times_s"] = {name: [a - started, b - started] for name, (a, b) in (
        ("opening", opening), ("b", (b_start, b_end)), ("release", (release_start, release_end)), ("closing", closing))}
    if origins is None:
        return out
    origin = sum(origins) / 2
    error = (origins[1] - origins[0] + max(b_end - b_start, release_end - release_start)) / 2
    out["clock_error_s"] = error
    if error > wavmeasure.RISE_WINDOW_MS / 1000:
        return out
    import sections
    marks = first + last
    clicks = max(sum(all(abs(t - mark) > sections.PLACE_TOLERANCE_S for mark in marks)
                     for t, _ in channel["clicks"]) for channel in summary["channels"][:2])
    out.update(b_s=(b_start + b_end) / 2 - origin, release_s=(release_start + release_end) / 2 - origin, clicks=clicks)
    return live_figures(samples[:int((last[0] - RELEASE_GUARD_S) * rate)], rate, out)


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
    rate, samples, summary = finish(rig, handle)
    sets(rig, reverb_freeze=0)
    clicks = summary["channels"][0]["clicks"]
    import sections
    return {"amplitude": CLICK_PROOF_AMP, "clicks": clicks, "pair": bool(sections.pair_found(clicks))}


def reverb_hold(rig):
    """16.1 (see judge.reverb_hold)."""
    rig.listen(SECTION)
    out = {"shimmers": {}}
    try:
        out.update(begin(rig))
        for shimmer in ("0", "1"):
            sets(rig, shimmer_reverb=shimmer)
            time.sleep(4)  # what sounded before has gone
            trial = {"control": unfrozen_tail(rig, "rf-tail-s" + shimmer)}
            time.sleep(4)
            trial.update(frozen_hold(rig, "rf-hold-s" + shimmer))
            time.sleep(4)
            trial["live"] = released_live(rig, "rf-live-s" + shimmer)
            out["shimmers"][shimmer] = trial
        sets(rig, shimmer_reverb=0)
        time.sleep(4)
        out["click_proof"] = click_proof(rig)
    finally:
        end(rig)
    out["consoles"], out["faults"] = rig.quiet()
    rig.save_json(SECTION, "reverb-hold", out)
    rig.verdict("16.1", *judge.reverb_hold(out), evidence="16/reverb-hold.json")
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


def unfrozen_change(rig, name, **values):
    """A playing into the live reverb, `values` set 5 s into a 10 s take:
    the first 2 s against the last 2.5 s (the take starts 1-2 s late)."""
    play(rig, 1)
    time.sleep(3)
    handle = rig.record_start(10, name)
    time.sleep(5)
    sets(rig, **values)
    rate, samples, _ = finish(rig, handle)
    stop(rig)
    first, last = figures(samples, rate, 0.5, 2.5), figures(samples, rate, 7.0, 9.5)
    return {"level_db": round(last["level_db"] - first["level_db"], 2),
            "tilt_db": round(last["tilt_db"] - first["tilt_db"], 2),
            "band_db": round(wavmeasure.band_change_db(first, last), 2)}


def frozen_events(rig, name, events, after_s=8.0):
    """A frozen and stopped, then each (offset s from the freeze, params)
    set, then released at the last offset with nothing playing. Returns
    each span between events placed by the release ((start, end) s in the
    take), the rate, samples, the clicks and the release's tail."""
    play(rig, 1)
    time.sleep(3)
    handle = rig.record_start(events[-1][0] + after_s + 6, name)
    time.sleep(3)
    frozen_at = sets(rig, reverb_freeze=1)
    time.sleep(0.5)
    stop(rig)
    moments = []
    for offset, values in events:
        wait_until(frozen_at + offset)
        moments.append(sets(rig, **values))
    time.sleep(after_s)
    rate, samples, summary = finish(rig, handle)
    fall = wavmeasure.fall_start(samples, rate)
    if fall is None:
        return None
    places = [fall - (moments[-1] - m) for m in [frozen_at + 0.5] + moments]
    spans = [(a + 0.7, b - RELEASE_GUARD_S) for a, b in zip(places, places[1:])]
    tail = wavmeasure.tail(samples, rate, fall)
    return {"spans": spans, "rate": rate, "samples": samples, "clicks": section4.clicks_of(summary),
            "tail_s": tail_seconds(tail), "cut": tail["cut"], "drop_db": round(tail["max_drop_db"], 2),
            "after": tail["after_crossing"], "fall_s": fall}


def reverb_moves(rig):
    """16.2 (see judge.reverb_moves)."""
    rig.listen(SECTION)
    out = {}
    try:
        out.update(begin(rig))
        time.sleep(2)
        tail_at_size = unfrozen_tail(rig, "rm-tail")
        time.sleep(4)
        control = unfrozen_change(rig, "rm-size-control", reverb_size=SMALL_SIZE)
        time.sleep(4)
        tail_at_small = unfrozen_tail(rig, "rm-tail-small")
        sets(rig, reverb_size=SIZE)
        time.sleep(6)
        taken = frozen_events(rig, "rm-size", [(6.0, {"reverb_size": SMALL_SIZE}), (12.0, {"reverb_freeze": 0})])
        if taken:
            first, second = [figures(taken["samples"], taken["rate"], a, b) for a, b in taken["spans"]]
            out["size"] = {"frozen_change": {"level_db": round(second["level_db"] - first["level_db"], 2),
                                             "tilt_db": round(second["tilt_db"] - first["tilt_db"], 2)},
                           "control_change": control, "release_tail_s": taken["tail_s"],
                           "release_cut": taken["cut"], "tail_at_size_s": tail_at_size.get("tail_s"),
                           "release_drop_db": taken["drop_db"], "small_drop_db": tail_at_small.get("drop_db"),
                           "released_after": taken["after"], "small_after": tail_at_small.get("after"),
                           "large_after": tail_at_size.get("after"),
                           "tail_at_small_s": tail_at_small.get("tail_s"), "small_cut": tail_at_small.get("cut"),
                           "reference_cut": tail_at_size.get("cut"), "clicks": taken["clicks"]}
        sets(rig, reverb_size=SIZE)
        time.sleep(6)
        out["held"] = held_shown(rig)
        out["shimmer_control"] = unfrozen_change(rig, "rm-shimmer-control", shimmer_reverb=1)
        sets(rig, shimmer_reverb=0)
        time.sleep(6)
        taken = frozen_events(rig, "rm-damp", [(4.0, {"reverb_damp": 0.9}), (8.0, {"reverb_damp": 0.1}),
                                               (12.0, {"reverb_damp": DAMP}), (16.0, {"shimmer_reverb": 1}),
                                               (20.0, {"reverb_freeze": 0})])
        sets(rig, shimmer_reverb=0, reverb_damp=DAMP)
        if taken:
            spans = [figures(taken["samples"], taken["rate"], a, b) for a, b in taken["spans"]]
            base, dark, bright, back, shimmer = spans
            out["damp"] = {"tilt": {"0.5": round(base["tilt_db"], 2), "0.9": round(dark["tilt_db"], 2),
                                    "0.1": round(bright["tilt_db"], 2), "back": round(back["tilt_db"], 2)},
                           "level": {"0.5": round(base["level_db"], 2), "back": round(back["level_db"], 2)},
                           "clicks": taken["clicks"]}
            out["shimmer"] = {"frozen_change": {"level_db": round(shimmer["level_db"] - back["level_db"], 2),
                                                "band_db": round(wavmeasure.band_change_db(back, shimmer), 2)},
                              "control_change": {"band_db": out["shimmer_control"]["band_db"]}}
        time.sleep(6)
        live = released_live(rig, "rm-new-sound")
        out["new_sound"] = {"take": live}
    finally:
        end(rig)
    out["consoles"], out["faults"] = rig.quiet()
    rig.save_json(SECTION, "reverb-moves", out)
    rig.verdict("16.2", *judge.reverb_moves(out), evidence="16/reverb-moves.json")
    return 0
