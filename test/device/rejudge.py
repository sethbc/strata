"""Verdicts written again from the evidence already saved, with no device
(`rig.sh rejudge`): after a rule changes in judge.py (logged in
test/device/rule-changes.md), every row whose evidence the rig saves is
judged again from the same files, so a row never keeps a verdict its rule
no longer gives. ENTRIES names one item, its evidence file under the
output folder and how to judge it; GROUPS a step's judge that writes
several items from its files (17.4, 17.6 and 17.7; #1386, #1387 and #1384;
6.1). An item whose file is missing is skipped and said, and so is one
whose verdict now rests on other evidence (a refusal the step judged from
device.sh's exit, say): a rejudge never replaces a newer verdict with an
older file's. NOT_REJUDGED names each verdict a step writes that no saved
file can give again, and why (a test holds every verdict to one of the
three)."""
import glob
import os
import re

import judge


def background(rig):
    """The CM3 proxy's idle background (xruns/xr600.json: 30 s at 600 MHz,
    Strata loaded, its voices stopped) and the clock sweep with seven synth
    voices (xruns/xr-sweep.json), when measured."""
    out = {}
    idle = rig.read_json(os.path.join("xruns", "xr600.json"), None)
    if idle and "600_stopped" in idle:
        out["background"] = {"xruns": idle["600_stopped"], "window_s": idle.get("window_s", 30), "mhz": 600}
    sweep = rig.read_json(os.path.join("xruns", "xr-sweep.json"), None)
    if sweep:
        out["sweep"] = sweep.get("sweep")
        out["full_speed_silent"] = sweep.get("full_speed_7_3_silent")
    events = rig.read_json(os.path.join("17", "drops-by-event.json"), None) or []
    switches = [e for e in events if e.get("event") == "fast source switches"]
    if switches:
        out["switches"] = {"lua_sent": switches[-1]["lua_sent"], "sclang_received": switches[-1]["sclang_received"]}
    return out


def cm3(item, name):
    def run(rig, out):
        context = background(rig)
        if item != "7.3":
            context.pop("full_speed_silent", None)
            context.pop("switches", None)
        return judge.cm3_load(dict(out, **context), item)
    return item, "7/%s.json" % name, run


def pixels(issue):
    return issue, "L10/pixels.json", lambda rig, out: judge.pixel_exact(out["states"], proof=out.get("proof"),
                                                                        issue=issue, checks=out.get("checks"))


def plain(item, evidence, rule):
    """An item judged from its one file by one judge function."""
    return item, evidence, lambda rig, out: rule(out)


ENTRIES = [
    plain("3.1", "3/take-save.json", judge.take_save),
    plain("3.2", "3/pitch-44k.json", judge.pitch),
    plain("3.3", "3/long-save.json", judge.long_save),
    plain("3.4", "3/restored.json", judge.restored),
    plain("4.1", "4/freeze-hold.json", judge.freeze_hold),
    plain("4.2", "4/loop-region.json", judge.loop_region),
    plain("4.3", "4/variation.json", judge.variation),
    plain("4.4", "4/filter-sends.json", judge.filter_sends),
    plain("7.1", "7/tier-auto.json", judge.tier_auto),
    cm3("7.2", "seven-synths"),
    cm3("7.3", "max-size-switches"),
    cm3("7.4", "buffer-variation-filter"),
    plain("7.5", "7/save-take.json", judge.cm3_save),
    plain("17.1", "17/first-run.json", judge.first_run),
    plain("17.2", "17/tour-stop.json", judge.tour_stop),
    plain("17.3", "17/restore.json", judge.restore),
    ("17.8", "17/lost-replies.json", lambda rig, out: judge.lost_replies(out["counts"], out["synced_lines"],
                                                                         events=out.get("events"))),
    cm3("17.10", "halo"),
    plain("#1350", "17/karplus-level.json", judge.karplus_level),
    plain("#1379", "late/late-load-start.json", judge.late_load_start),
    plain("#1382", "late/late-take.json", judge.late_take),
    pixels("#1377"),
    pixels("#1380"),
    ("#1385", "L10/backups.json", lambda rig, out: judge.backups_gave_way(out["trials"])),
    plain("#1389", "L10/restore.json", judge.restore_after_sets),
    plain("#1392", "1392/type-costs.json", judge.type_costs),
]


def each_set_group(rig):
    import section17
    section17.judge_each_set(rig)


def reloads_group(rig):
    import landing10
    landing10.judge_reloads(rig)


def soak_group(rig):
    import sections
    sections.rejudge_soak(rig)


def load_gaps_group(rig):
    import section1388
    section1388.judge_load_gaps(rig)


def gate_group(rig):
    import section1391
    section1391.judgment(rig)


# (items, the files any one of which the judge reads, the judge)
GROUPS = [
    (("17.4", "17.6", "17.7"), ("17/each-set-pi4.json", "17/each-set-cm3-proxy.json"), each_set_group),
    (("#1386", "#1387", "#1384"), ("L10/reloads.json",), reloads_group),
    (("6.1",), ("6/soak.json",), soak_group),
    (("#1388", "#1404"), ("1388/load-gaps-high-16s-085a86bb.json",), load_gaps_group),
    (("#1391",), ("1391/count-proof.json", "1391/gated.json", "1391/unpaced.json"), gate_group),
]

# The verdicts a step writes that no saved file gives again
NOT_REJUDGED = {
    "17.9": "judged by `step first_run` from device.sh set-aside's own output at the session's first set-aside "
            "only (17/set-aside.txt); a later window's set-aside says nothing about the first",
}


def covered():
    """Every item rejudge can judge again."""
    return {entry[0] for entry in ENTRIES} | {item for items, _, _ in GROUPS for item in items}


COUNTS_LOST = re.compile(r"#1391: (\d+) of (\d+) engine commands lost")
COUNTS_NONE_LOST = re.compile(r"In-band counts: (\d+) of (\d+) engine commands received")
BROKEN = re.compile(r"^engine broken: (.*) \(([^()]*)\); the step's own reading: ")


def carried(entry):
    """What a rejudge keeps from the verdict it replaces: the broken engine
    its run saw and the in-band counts its run read (stored with the
    verdict, or read from the text of one written before they were)."""
    entry = entry or {}
    kept = {k: entry[k] for k in ("engine_broken", "counted", "counts") if k in entry}
    what = entry.get("what") or ""
    if "engine_broken" not in kept and BROKEN.search(what):
        kept["engine_broken"] = list(BROKEN.search(what).groups())
    if "counted" not in kept:
        lost, whole = COUNTS_LOST.search(what), COUNTS_NONE_LOST.search(what)
        if lost:
            kept.update(counted=True, counts={"lua_sent": int(lost.group(2)),
                                              "sclang_received": int(lost.group(2)) - int(lost.group(1))})
        elif whole:
            kept.update(counted=True, counts={"lua_sent": int(whole.group(2)), "sclang_received": int(whole.group(1))})
        elif "in-band counts unread" in what:
            kept.update(counted=True, counts=None)
    return kept


def rests_on(rig, item, evidence):
    """Whether the item's verdict now (if any) rests on this evidence file:
    a verdict a step judged from something else (a refusal) is left alone."""
    entry = rig.read_json("verdicts.json", {}).get(item)
    return entry is None or evidence in (entry.get("evidence") or "")


def rejudge(rig, only=None):
    """Each entry and group judged again from its saved files (all, or the
    items in `only`); returns the items written."""
    done = []
    for item, evidence, run in ENTRIES:
        if only and item not in only:
            continue
        out = rig.read_json(evidence, None)
        if out is None:
            rig.log("rejudge %s: no %s" % (item, evidence))
            continue
        if not rests_on(rig, item, evidence):
            rig.log("rejudge %s: its verdict rests on other evidence than %s: left as it is" % (item, evidence))
            continue
        verdict, what = run(rig, out)
        before = rig.read_json("verdicts.json", {}).get(item) or {}
        rig.verdict(item, verdict, what, evidence=before.get("evidence") or evidence, judged_from=evidence,
                    kept=carried(before))
        done.append(item)
    for items, files, run in GROUPS:
        if only and not set(items) & set(only):
            continue
        present = [f for f in files if glob.glob(os.path.join(rig.out, f))]
        if not present:
            rig.log("rejudge %s: no %s" % (", ".join(items), " or ".join(files)))
            continue
        if not all(rests_on(rig, item, present[0]) for item in items):
            rig.log("rejudge %s: a verdict rests on other evidence than %s: left as it is" % (", ".join(items),
                                                                                              present[0]))
            continue
        run(rig)
        done += list(items)
    return done
