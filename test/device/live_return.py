"""Clock-bracketed broadband return to the live FDN for sections 16.1 and 16.2."""
import math
import re

import wavmeasure


def record(value):
    """An optional JSON observation. A null or non-object is unread."""
    return value if isinstance(value, dict) else {}


def controls_of(take):
    controls = record(take.get("controls"))
    return {kind: record(controls.get(kind)) for kind in ("unchanged", "delayed")}


def endpoint_states(take):
    kind = take.get("kind")
    held = int(kind == "delayed")
    frozen = int(kind != "unchanged")
    states = {"opening": 1, "closing": 1, "initial_frozen": 0, "a_playing": 1, "a_stopped": 1, "hold": frozen,
              "before_b": 0, "b_playing": 1, "before_release": frozen, "release": held}
    if held:
        states.update(before_delayed=1, delayed=0)
    import section16
    observed = record(take.get("observed"))
    fixed = record(take.get("setup")).get("b_source") == "fixed-wave"
    return section16.live_voice_present(take.get("before_b_tree"), fixed) == 0 and all(observed.get(k) == v for k, v in states.items())


def placement(take):
    """Map the actual command brackets onto the recording, retaining their full uncertainty."""
    import section16
    import sections
    times = record(take.get("command_times_s"))
    first, last = take.get("clock_pair_s"), take.get("closing_pair_s")
    if not all(section16.ordered(p) for p in (first, last, *(times.get(k) for k in ("opening", "b", "release", "closing")))):
        return
    if any(abs(p[1] - p[0] - 1) > sections.PLACE_TOLERANCE_S for p in (first, last)):
        return
    origin = section16.clock_origin(first, times["opening"], last, times["closing"])
    if not origin:
        return
    b, r = ([times[k][0] - origin[1], times[k][1] - origin[0]] for k in ("b", "release"))
    if not first[1] < b[0] <= b[1] < r[0] <= r[1] < last[0]:
        return
    error = max(b[1] - b[0], r[1] - r[0]) / 2
    if "clock_source" in take:
        if take["clock_source"] != "device-monotonic" or not endpoint_states(take):
            return
        if take.get("kind") == "delayed":
            delayed = times.get("delayed")
            if not section16.ordered(delayed) or not times["release"][1] < delayed[0] <= delayed[1] < times["closing"][0]:
                return
            error = max(error, (delayed[1] - delayed[0] + origin[1] - origin[0]) / 2)
    return b, r, error


def bounds(take):
    import section16
    placed = placement(take)
    if not placed:
        return
    b, r, error = placed
    if error > wavmeasure.RISE_WINDOW_MS / 1000 or not all(
            section16.matches(take.get(key), value) for key, value in
            (("clock_error_s", error), ("b_s", sum(b) / 2), ("release_s", sum(r) / 2))):
        return
    return r


def grid_ranges(rate, lo, hi, width, reference_s, read_window, compare):
    ref_start, ref_end = (round(t * rate) for t in reference_s)
    hop = width // 2
    starts = list(range((lo + hop - 1) // hop * hop, hi + ref_end - width + 1, hop))
    spectra = {s: read_window(s) for s in starts}
    # For each inclusive/exclusive bound take the adjacent integer samples too.
    # Between breakpoints the reference and weak windows are constant and only
    # the subtraction of the command time varies (linearly).
    placements = {lo, hi}
    for s in starts:
        for edge in (s, s - ref_start, s + width - ref_end):
            placements.update(t for t in (edge - 1, edge, edge + 1) if lo <= t <= hi)
    results = []
    for t in sorted(placements):
        reference = [s for s in starts if t + ref_start <= s and s + width <= t + ref_end]
        before = [s for s in starts if t <= s < t + ref_start]
        if not before or not reference:
            return
        spread, weak = compare(spectra, reference, before)
        results.append((spread, (weak[-1] - t) / rate if weak else 0,
                        (weak[-1] + width - t) / rate if weak else 0))
    return {"placements": len(results), "windows": len(starts),
            "spread_db": [min(x[0] for x in results), max(x[0] for x in results)],
            "back_s": [min(x[1] for x in results), max(x[2] for x in results)]}


def broadband_reference(take):
    """Seconds from nominal release, fixed by command receipts before looking at audio."""
    import section16
    if "b_source" not in record(take.get("setup")):
        return None  # original saw captures used the nominal 5–8 s reference
    delay = 0
    if take.get("kind") == "delayed":
        times = take["command_times_s"]  # placement already checked both brackets
        delay = times["delayed"][1] - times["release"][0]
    return [delay + edge for edge in section16.LIVE_REF_S]


def clock_grid(samples, rate, release, broadband_reference_s=None):
    """Fixed half-second spectra and overlapping B-band FFTs on the WAV sample clock."""
    import judge
    import section16
    lo, hi = math.floor(release[0] * rate), math.ceil(release[1] * rate)
    width = round(section16.LIVE_STEP_S * rate)
    if width < section16.STAGE_FFT_SIZE or lo < 0 or hi + round(section16.LIVE_REF_S[1] * rate) > len(samples):
        return

    def broadband(spectra, reference, before):
        bands = zip(*(spectra[s]["bands_db"] for s in reference))
        mean = {"bands_db": [wavmeasure.power_db(sum(10 ** (v / 10) for v in band) / len(reference)) for band in bands]}
        def distance(s):
            return wavmeasure.band_change_db(spectra[s], mean, keep_level=True)
        return max(distance(s) for s in reference), [s for s in before if distance(s) > judge.LIVE_CLOSE_DB]

    reference = broadband_reference_s or section16.LIVE_REF_S
    grid = {}
    if hi + round(reference[1] * rate) <= len(samples):
        grid = grid_ranges(rate, lo, hi, width, reference,
                           lambda s: section16.figures(samples, rate, s / rate, (s + width) / rate), broadband) or {}
        if broadband_reference_s is not None:
            grid["broadband_reference_s"] = reference
    size = wavmeasure.band_rise_fft_size(int(rate * wavmeasure.RISE_WINDOW_MS / 2000))
    def b_level(s):
        return wavmeasure.bands_of(wavmeasure.power_spectrum(samples, s, size), rate, [section16.B_BAND], size)[0]
    def b_comparison(levels, reference, before):
        floor = min(levels[s] for s in reference)
        return 0, [s for s in before if levels[s] < floor - judge.LIVE_CLOSE_DB]

    b_grid = grid_ranges(rate, lo, hi, size, section16.LIVE_REF_S, b_level, b_comparison)
    grid.update(release_s=release, b_back_s=b_grid["back_s"], b_windows=b_grid["windows"],
                b_placements=b_grid["placements"])
    return grid


def instrument(take, kind, key="back_s"):
    """The readbacks and acoustic controls required for a broadband observation."""
    import judge
    import section16
    release = bounds(take)
    grid = record(take.get("grid"))
    setup = record(take.get("setup"))
    observed = record(take.get("observed"))
    scan = record(take.get("b_scan"))
    if not release or grid.get("release_s") != release or not section16.ordered(grid.get(key)):
        return
    if "b_source" in setup:
        if setup["b_source"] != "fixed-wave" or take.get("clock_source") != "device-monotonic":
            return
        if key == "back_s":
            reference = broadband_reference(take)
            if grid.get("broadband_reference_s") != reference or release[1] + reference[1] > take["closing_pair_s"][0] - section16.RELEASE_GUARD_S:
                return
    counts = ("windows", "placements") if key == "back_s" else ("b_windows", "b_placements")
    if not all(isinstance(grid.get(k), int) and grid[k] > 0 for k in counts):
        return
    if key == "back_s" and (not section16.ordered(grid.get("spread_db")) or grid["spread_db"][1] > judge.LIVE_CLOSE_DB):
        return
    if not setup.get("board") or not setup.get("host") or setup.get("tier") != "high" or setup.get("voices") != "true":
        return
    settings = (("size", section16.SIZE), ("damp", section16.DAMP), ("shimmer", setup.get("requested_shimmer")))
    if setup.get("requested_shimmer") not in (0, 1) or not all(section16.matches(setup.get(k), v) for k, v in settings):
        return
    states = {"initial_frozen": 0, "b_playing": 1, "a_playing": 1, "a_stopped": 1, "hold": int(kind != "unchanged"), "release": int(kind == "delayed")}
    if take.get("kind") != kind or take.get("flat_tops") != 0 or not all(observed.get(k) == v for k, v in states.items()):
        return
    if (not section16.number(scan.get("live_floor_dbfs")) or scan["live_floor_dbfs"] < judge.LATE_SILENT_DB
            or not section16.number(scan.get("live_floor_rise_db")) or scan["live_floor_rise_db"] <= judge.SAME_BAND_DB):
        return
    if kind == "unchanged":
        entry = take.get("entered_s")
        if (not section16.number(entry) or not section16.number(take.get("entry_window_s")) or
                entry + take["entry_window_s"] < take["b_s"] - take["clock_error_s"] or
                entry + take["entry_window_s"] >= release[0] or
                not section16.number(scan.get("settled_floor_rise_db")) or scan["settled_floor_rise_db"] <= judge.SAME_BAND_DB or
                not section16.number(scan.get("settled_floor_dbfs")) or scan["settled_floor_dbfs"] < judge.LATE_SILENT_DB):
            return
    if kind == "delayed":
        times = take["command_times_s"]
        delayed = times.get("delayed")
        if (not section16.number(take.get("entered_s")) or not section16.number(take.get("entry_window_s"))
                or take["entered_s"] - take["entry_window_s"] - release[1] <= judge.LIVE_BACK_S
                or not section16.number(scan.get("frozen_peak_rise_db")) or scan["frozen_peak_rise_db"] > judge.SAME_BAND_DB
                or not section16.ordered(delayed) or observed.get("delayed") != 0
                or delayed[0] - times["release"][1] <= judge.LIVE_BACK_S or delayed[1] >= times["closing"][0]):
            return
    return grid[key]


def matching_receipt(take, capture, side):
    return (isinstance(capture, str) and re.fullmatch("[0-9a-f]{32}", capture)
            and take.get("capture") == capture and type(take.get("channel")) is int and take["channel"] == side)


def actual_take(take, capture, side):
    # Historic unlabelled observations can still witness an independent fault.
    # A recorded conflicting source cannot describe this output.
    take = record(take)
    if ("channel" in take and take["channel"] != side) or ("capture" in take and capture and take["capture"] != capture):
        return {}
    return take


def judge_return(take, label, problems, short, shimmer, capture, side):
    import judge
    controls = controls_of(take)
    sham, delayed = (controls.get(k) or {} for k in ("unchanged", "delayed"))
    setup = record(take.get("setup"))
    matched = (all(matching_receipt(t, capture, side) for t in (take, sham, delayed)) and
               setup.get("requested_shimmer") == shimmer and setup == sham.get("setup") == delayed.get("setup"))
    for key, measure in (("back_s", "broadband"), ("b_back_s", "B-band")):
        sham_back, late_back = instrument(sham, "unchanged", key), instrument(delayed, "delayed", key)
        if (not matched or not sham_back or sham_back[1] > judge.LIVE_BACK_S
                or not late_back or late_back[0] <= judge.LIVE_BACK_S):
            short.append("%s: %s return unqualified by its matched continuously live and delayed controls" % (label, measure))
            continue
        back = instrument(take, "normal", key)
        if not back:
            short.append("%s: %s reference or its command-clock placement unqualified" % (label, measure))
        elif back[0] > judge.LIVE_BACK_S:
            problems.append("%s: %s not back to the live reverb within %g s of release" % (label, measure, judge.LIVE_BACK_S))
        elif back[1] > judge.LIVE_BACK_S:
            short.append("%s: %s windows cross the live return deadline" % (label, measure))
