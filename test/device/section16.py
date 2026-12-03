"""Section 16 of #6 (the high tier's reverb freeze), by ear (`step
reverb_hold`, 16.1, and `reverb_moves`, 16.2): voice 1 a saw at 220 Hz
(sound A) and voice 7 a saw at 990 Hz (sound B, between A's harmonics),
each with its dry level at 0 and only its reverb send, so Strata's output
is the reverb's return alone; the other voices muted, the scene tour and
the patterns stopped. Every event in a take is placed by the release that
ends it (`wavmeasure.fall_start`, or `band_rise` where B enters at a
release) and the rig's own wall-clock gaps between its sends. Voices 1
and 7's params, every mute and the globals set are kept in `rig_kept4`
(section4's keep) and put back, the freeze released first."""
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
LIVE_REF_S = (5.0, 8.0)  # the live reverb's reference: this long after B entered at the release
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
    return {"fall_s": round(fall, 3), "tail_s": round(tail["seconds_to_minus_40_db"], 3), "cut": tail["cut"],
            "hold": rounded(trend)}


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
    return dict(out, fall_s=round(fall, 3), hold=rounded(trend), release_tail_s=round(tail["seconds_to_minus_40_db"], 3),
                release_cut=tail["cut"])


def released_live(rig, name):
    """A frozen and stopped, B played into the frozen reverb, the freeze
    released with B playing: where B enters (at the release), B's band
    frozen before and with B, the return to B's live reverb."""
    play(rig, 1)
    time.sleep(3)
    handle = rig.record_start(26, name)
    time.sleep(3)
    frozen_at = sets(rig, reverb_freeze=1)
    time.sleep(0.5)
    stop(rig)
    wait_until(frozen_at + 3.5)
    b_at = time.time()
    play(rig, 7)
    wait_until(b_at + 5)
    released_at = sets(rig, reverb_freeze=0)
    rate, samples, summary = finish(rig, handle)  # B plays to the take's end: band_rise needs it risen to the end
    stop(rig)
    out = {"clicks": section4.clicks_of(summary), "b_before_release_s": round(released_at - b_at, 2)}
    entered = wavmeasure.band_rise(samples, rate, B_BAND)
    if entered is None or entered + LIVE_REF_S[1] > len(samples) / rate:
        return dict(out, entered_s=entered, back_s=None)
    gap = released_at - b_at
    before = figures(samples, rate, entered - gap - 3.0, entered - gap - 0.3)
    with_b = figures(samples, rate, entered - gap + 0.5, entered - RELEASE_GUARD_S)
    live = figures(samples, rate, entered + LIVE_REF_S[0], entered + LIVE_REF_S[1])
    steps = int(LIVE_REF_S[0] / LIVE_STEP_S)
    distances = [wavmeasure.band_change_db(figures(samples, rate, entered + i * LIVE_STEP_S,
                                                   entered + (i + 1) * LIVE_STEP_S), live, keep_level=True)
                 for i in range(steps)]
    spread = [wavmeasure.band_change_db(figures(samples, rate, entered + LIVE_REF_S[0] + i * LIVE_STEP_S,
                                                entered + LIVE_REF_S[0] + (i + 1) * LIVE_STEP_S), live, keep_level=True)
              for i in range(int((LIVE_REF_S[1] - LIVE_REF_S[0]) / LIVE_STEP_S))]
    return dict(out, entered_s=round(entered, 3), back_s=back_seconds(distances, LIVE_STEP_S, judge.LIVE_CLOSE_DB),
                distances=[round(d, 2) for d in distances], live_spread_db=round(max(spread), 2),
                frozen_distance_db=round(wavmeasure.band_change_db(with_b, live, keep_level=True), 2),
                frozen_rise_db=round(with_b["extra_db"] - before["extra_db"], 2),
                live_rise_db=round(live["extra_db"] - before["extra_db"], 2))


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


HELD_TEXTS = ('rig.goto_page("FX"); local found; for _ = 1, 40 do local d = rig.drawing("FX", "held"); '
              'for _, t in ipairs(d.texts) do if tostring(t.text):match("^size") then found = d end end; '
              'if found then break end; enc(2, 1) end; local texts = {}; '
              'for _, t in ipairs(found and found.texts or {}) do texts[#texts + 1] = tostring(t.text) end; '
              'print("rig-texts " .. table.concat(texts, "|"))')


def size_row_texts(rig):
    reply = rig.device.lua(HELD_TEXTS, wait=10, until="rig-texts")
    lines = [line.split("rig-texts ", 1)[1] for line in reply.splitlines() if "rig-texts " in line]
    return lines[-1].split("|") if lines else None


def held_shown(rig):
    """FX's size row's texts frozen and unfrozen (the page put back after)."""
    page = rig.device.lua_value("rig.page()")
    sets(rig, reverb_freeze=1)
    time.sleep(0.5)
    frozen = size_row_texts(rig)
    sets(rig, reverb_freeze=0)
    time.sleep(0.5)
    unfrozen = size_row_texts(rig)
    rig.device.lua('rig.goto_page("%s")' % page, wait=3)

    def shows(texts):
        return None if not texts else any("held" in t for t in texts)
    return {"frozen": shows(frozen), "unfrozen": shows(unfrozen), "frozen_texts": frozen, "unfrozen_texts": unfrozen}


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
            "tail_s": tail["seconds_to_minus_40_db"], "cut": tail["cut"], "fall_s": fall}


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
        sets(rig, reverb_size=SIZE)
        time.sleep(6)
        taken = frozen_events(rig, "rm-size", [(6.0, {"reverb_size": SMALL_SIZE}), (12.0, {"reverb_freeze": 0})])
        if taken:
            first, second = [figures(taken["samples"], taken["rate"], a, b) for a, b in taken["spans"]]
            out["size"] = {"frozen_change": {"level_db": round(second["level_db"] - first["level_db"], 2),
                                             "tilt_db": round(second["tilt_db"] - first["tilt_db"], 2)},
                           "control_change": control, "release_tail_s": round(taken["tail_s"], 3),
                           "release_cut": taken["cut"], "tail_at_size_s": tail_at_size.get("tail_s"),
                           "clicks": taken["clicks"]}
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
        if live.get("frozen_rise_db") is not None:
            out["new_sound"] = {"frozen_rise_db": live["frozen_rise_db"], "live_rise_db": live["live_rise_db"],
                                "take": live}
    finally:
        end(rig)
    out["consoles"], out["faults"] = rig.quiet()
    rig.save_json(SECTION, "reverb-moves", out)
    rig.verdict("16.2", *judge.reverb_moves(out), evidence="16/reverb-moves.json")
    return 0
