"""The complete acoustic decays compared in Section 16.2, without a new pass threshold."""
import math


def profile(after, limit):
    """Read the saved absolute RMS envelope and locate its stock crossing and every later excursion."""
    if not isinstance(after, dict) or not isinstance(after.get("trace"), dict):
        return None
    trace = after["trace"]
    levels, ref, step = (trace.get(k) for k in ("levels_dbfs", "reference_dbfs", "step_s"))
    def finite(n):
        return type(n) in (float, int) and math.isfinite(n)
    if not isinstance(levels, list) or not levels or not all(map(finite, levels)):
        return None
    if not finite(ref) or not finite(step) or step <= 0:
        return None
    crossed = next((i for i, level in enumerate(levels) if level < ref - 40), None)
    if crossed is None:
        return {"crossing": None, "duration": len(levels) * step, "final": levels[-1], "reference": ref}
    remaining = levels[crossed:]
    peak = max(remaining)
    if not finite(after.get("seconds")) or not finite(after.get("peak_db")):
        return None
    if not math.isclose(after["seconds"], len(remaining) * step) or not math.isclose(after["peak_db"], peak - ref):
        return None
    active = [i for i, level in enumerate(remaining) if level - ref > limit]
    runs = []
    for index in active:
        if runs and index == runs[-1][1] + 1:
            runs[-1][1] = index
        else:
            runs.append([index, index])
    return {"levels": levels, "step": step, "crossing": crossed * step, "windows": len(remaining), "reference": ref,
            "peak": peak, "peak_time": remaining.index(peak) * step, "exceeding": active,
            "runs": len(runs), "longest": max((b - a + 1 for a, b in runs), default=0) * step}


def relative_mean_square(trace, count):
    levels = trace["levels"][:count]
    peak = max(levels)
    mean = math.fsum(10 ** ((level - peak) / 10) for level in levels) / count
    return peak - trace["reference"] + 10 * math.log10(mean)


def describe(size, matched, limit, watch, large_placed=False):
    """Per-take observations over each recording and a like-for-like comparison over their common watch."""
    reports, traces = [], {}
    for name, key, crossing_key in (("released", "released_after", "release_tail_s"),
                                    ("ordinary 0.3", "small_after", "tail_at_small_s"),
                                    ("ordinary 0.8", "large_after", "tail_at_size_s")):
        trace = profile(size.get(key), limit)
        if trace is None:
            continue
        if trace["crossing"] is None:
            reports.append("%s tail: no -40 dB crossing in %.3f s from %.2f dBFS, final %.2f dBFS" %
                           (name, trace["duration"], trace["reference"], trace["final"]))
            continue
        if round(trace["crossing"], 3) == size.get(crossing_key):
            traces[key] = trace
        else:
            reports.append("%s envelope crossing differs from or lacks its saved decay time" % name)
        active, step = trace["exceeding"], trace["step"]
        last = ", last at %.3f s" % (active[-1] * step) if active else ""
        windows = "window" if len(active) == 1 else "windows"
        runs = "run" if trace["runs"] == 1 else "runs"
        origin = ""
        if key == "large_after":
            origin = " from the acoustic fall" + ("" if large_placed else " (stop-to-crossing unverified)")
        reports.append("%s tail: reference %.2f dBFS, -40 dB at %.3f s%s; over %.3f s after crossing, "
                       "peak %.2f dB relative (%.2f dBFS) at %.3f s, %d %s in %d %s above %g dB, "
                       "longest %.3f s%s" % (name, trace["reference"], trace["crossing"], origin, trace["windows"] * step,
                       trace["peak"] - trace["reference"], trace["peak"], trace["peak_time"],
                       len(active), windows, trace["runs"], runs, limit, trace["longest"], last))
    released, ordinary = traces.get("released_after"), traces.get("small_after")
    if (matched and released and ordinary and released["step"] == ordinary["step"]
            and min(released["windows"], ordinary["windows"]) * released["step"] >= watch):
        common = min(len(released["levels"]), len(ordinary["levels"]))
        difference = relative_mean_square(released, common) - relative_mean_square(ordinary, common)
        count = min(released["windows"], ordinary["windows"])
        excess = sum(i < count for i in released["exceeding"]) - sum(i < count for i in ordinary["exceeding"])
        reports.append("matched size 0.3: over the common %.3f s after each crossing, released minus ordinary "
                       "%+d windows above %g dB; reference-normalized mean-square level difference over the common "
                       "%.3f s from the fall %+.2f dB" %
                       (count * released["step"], excess, limit, common * released["step"], difference))
    else:
        reports.append("whole-tail size 0.3 comparison unverified")
    return reports
