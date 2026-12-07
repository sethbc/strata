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
older file's. A verdict typed by hand (`rig.sh verdict --override`) is never
judged again, whatever its evidence names (#1800). NOT_REJUDGED names each verdict a step writes that no saved
file can give again, and why (a test holds every verdict to one of the
three)."""
import copy
import glob
import hashlib
import itertools
import json
import os
import re
import uuid

import judge
import large_reference
import section8_timing
import section13


# These four raw records and their reference files predate run IDs. A
# content fingerprint survives a copy or JSON reformatting. A missing new
# field in another file is never evidence that it was one of these runs.
LEGACY_PROXY_DIGESTS = {
    "7.2": "0bd70858a4d015817c8da64e4f83ac22be6a30cb5dbd2214cd52bf62bf05adc1",
    "7.3": "b949614991c05ad35e9691527e29fd330d850e492af519c8cad28ecd31bcb388",
    "7.4": "f38b31d23111e8ad01ceba3f466fc8fabe63d38a1bb964000ddc9a7fbee00639",
    "17.10": "c175c9dab945748d66ecb62c376965ad2fb4106e65c829c2b508ef878541b53c",
    "idle": "7fd3a69bb5bb2494df8f1d353ae747dce3ebffb1d062ddf6abf0ec33f6f04f01",
    "sweep": "8c43224fe09d08d43735941a2989c919e5f9602bd7695545241d91ba37fbb611",
}


def legacy_proxy(key, record):
    encoded = json.dumps(record, sort_keys=True, separators=(",", ":")).encode()
    return hashlib.sha256(encoded).hexdigest() == LEGACY_PROXY_DIGESTS.get(key)


def background(rig):
    """The CM3 proxy's idle background (xruns/xr600.json: 30 s at 600 MHz,
    Strata loaded, its voices stopped) and the clock sweep with seven synth
    voices (xruns/xr-sweep.json), when measured."""
    out = {}
    idle = rig.read_json(os.path.join("xruns", "xr600.json"), None)
    if legacy_proxy("idle", idle):
        out["background"] = {"xruns": idle["600_stopped"], "window_s": idle.get("window_s", 30), "mhz": 600}
    sweep = rig.read_json(os.path.join("xruns", "xr-sweep.json"), None)
    if legacy_proxy("sweep", sweep):
        out["sweep"] = sweep.get("sweep")
    return out


def cm3(item, name):
    def run(rig, out):
        if "idle_control" in out:
            return judge.cm3_load(out, item)
        if legacy_proxy(item, out):
            reference = background(rig)
            if "background" in reference:
                verdict, what = judge.cm3_load(dict(out, **reference), item)
                return verdict, what + " Legacy record: the historical comparison was separate from this run."
        return judge.cm3_load(dict(out, idle_control=None), item)
    return item, "7/%s.json" % name, run


def pixels(issue):
    return issue, "L10/pixels.json", lambda rig, out: judge.pixel_exact(out.get("states"), proof=out.get("proof"),
                                                                        issue=issue, checks=out.get("checks"))


def plain(item, evidence, rule):
    """An item judged from its one file by one judge function."""
    return item, evidence, lambda rig, out: rule(out)


def recording_load(rig, out, item):
    import section8_load
    return judge.record_load(section8_load.archived_cpu(rig, out), item)


ENTRIES = [
    plain("3.1", "3/take-save.json", judge.take_save),
    plain("3.2", "3/pitch-44k.json", judge.pitch),
    plain("3.3", "3/long-save.json", judge.long_save),
    plain("3.4", "3/restored.json", judge.restored),
    plain("4.1", "4/freeze-hold.json", judge.freeze_hold),
    ("13.8", "13/voice-preset.json", section13.rejudge),
    plain("16.1", "16/reverb-hold.json", judge.reverb_hold),
    ("16.2", "16/reverb-moves.json", large_reference.verdict),
    plain("16.3", "16/reverb-transitions.json", judge.reverb_transitions),
    plain("16.4", "16/reverb-cost.json", judge.reverb_cost),
    plain("16.5", "16/reverb-standard.json", judge.reverb_standard),
    plain("4.2", "4/loop-region.json", judge.loop_region),
    plain("4.3", "4/variation.json", judge.variation),
    plain("4.4", "4/filter-sends.json", judge.filter_sends),
    plain("8.6", "8/file-start.json", judge.file_start),
    plain("8.11", "8/setup-slot-length.json", judge.setup_slot_length),
    plain("7.1", "7/tier-auto.json", judge.tier_auto),
    cm3("7.2", "seven-synths"),
    cm3("7.3", "max-size-switches"),
    cm3("7.4", "buffer-variation-filter"),
    ("8.1", "8/record-load.json", lambda rig, out: recording_load(rig, out, "8.1")),
    ("8.2", "8/record-load.json", lambda rig, out: recording_load(rig, out, "8.2")),
    plain("7.5", "7/save-take.json", judge.cm3_save),
    plain("17.1", "17/first-run.json", judge.first_run),
    plain("17.2", "17/tour-stop.json", judge.tour_stop),
    plain("17.3", "17/restore.json", judge.restore),
    plain("17.8", "17/lost-replies.json", judge.lost_replies_report),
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


def sliced_link_group(rig):
    import sliced_link
    sliced_link.judgment(rig)


def transients_group(rig):
    import section12
    section12.judgment(rig)


def load_gaps_group(rig):
    import section1388
    section1388.judge_load_gaps(rig)


def gate_group(rig):
    import section1391
    section1391.judgment(rig, report_dependencies=True)


# (items, the files any one of which the judge reads, the judge)
GROUPS = [
    (("8.3",), tuple(section8_timing.manifest("8.3", board) for board in section8_timing.BOARDS),
     lambda rig: section8_timing.judgments(rig, "8.3")),
    (("8.5",), tuple(section8_timing.manifest("8.5", board) for board in section8_timing.BOARDS),
     lambda rig: section8_timing.judgments(rig, "8.5")),
    (("12.2",), ("12/sliced-link/*/final.json",), sliced_link_group),
    (("12.3",), ("12/transients-16.json", "12/transients-300.json"), transients_group),
    (("17.4", "17.6", "17.7"), ("17/each-set-pi4.json", "17/each-set-cm3-proxy.json"), each_set_group),
    (("#1386", "#1387", "#1384"), ("L10/reloads.json", "L10/soak.json"), reloads_group),
    (("6.1",), ("6/soak.json",), soak_group),
    (("#1388", "#1404"), ("1388/load-gaps-*.json",), load_gaps_group),
    (("#1391",), ("1391/count-proof.json", "1391/gated.json", "1391/unpaced.json",
                  "1391/count-proof-[0-9]*.json", "1391/gated-[0-9]*.json", "1391/unpaced-[0-9]*.json"), gate_group),
]

# The other files a row's judge reads beside its own (globs under the output
# folder): one missing is said by name, since the row is then judged without
# it (a new output folder needs them copied in from the run that wrote them)
BACKGROUND_FILES = ("xruns/xr600.json", "xruns/xr-sweep.json")
AUXILIARY = {
    "7.2": BACKGROUND_FILES, "7.3": BACKGROUND_FILES, "7.4": BACKGROUND_FILES, "17.10": BACKGROUND_FILES,
    # the times before the fix: every sclang console outside L10/ (landing10.times_before), rig.log's marks
    # and the recurrences
    "#1386": ("[!L]*/sclang-*.txt", "rig.log", "recurrences.json"),
}


def say_missing(rig, items):
    """Log each file AUXILIARY names for these items that the output folder
    lacks."""
    for item in items:
        for name in AUXILIARY.get(item, ()):
            if not glob.glob(os.path.join(rig.out, name)):
                rig.log("rejudge %s: no %s, so judged without it (copy it into the output folder from the run "
                        "that wrote it)" % (item, name))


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
COUNT_PREFIX = re.compile(r"^(?:in-band counts unread \(not known whether #1391\); |"
                          r"#1391: \d+ of \d+ engine commands lost in this step "
                          r"\(whether this verdict comes from them is not shown\)\. )")
BROKEN = re.compile(r"^engine broken: (.*) \(([^()]*)\); the step's own reading: ")


def carried(entry):
    """What a rejudge keeps from the verdict it replaces: the broken engine
    its run saw and the in-band counts its run read (stored with the
    verdict, or read from the text of one written before they were)."""
    entry = entry or {}
    kept = {k: entry[k] for k in ("engine_broken", "counted", "counts") if k in entry}
    what = entry.get("what") or ""
    broken = BROKEN.match(COUNT_PREFIX.sub("", what))
    if "engine_broken" not in kept and broken:
        kept["engine_broken"] = list(broken.groups())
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
    if item == "12.3" and evidence in ("12/transients-16.json", "12/transients-300.json"):
        import section12
        if section12.recoverable_pending(entry):
            return True
    return entry is None or evidence in [path.strip() for path in (entry.get("evidence") or "").split(",")]


def overridden(rig, item, caller="rejudge", drop=None):
    """The reason of the item's hand override (rig.sh verdict --override),
    logged under `caller` as left alone, or None: a rejudge never replaces
    a verdict a person typed, whatever file it cites (#1800). `drop`: the
    reason a person gave to drop it on purpose (`--drop-override`): None
    returned, the row judged again; the drop is logged when the row is
    written (KeepOverrides), so a row nothing writes logs only that its
    override stays."""
    reason = (rig.read_json("verdicts.json", {}).get(item) or {}).get("override")
    if reason and drop:
        return None
    if reason:
        rig.log("%s %s: a hand override (%s): left as it is" % (caller, item, reason))
    return reason


def pooled_observations(entry, ids, observed, original_complete=True, current_complete=True):
    """The original probe's IDs may be a subset. Counts describe the whole selection."""
    current = set(ids.values())
    previous = set(entry["evidence_ids"].values())
    required = set(entry.get("probe_ids") or previous)
    kept = {}
    if observed.get("engine_broken") and required <= current and (original_complete or entry.get("probe_ids")):
        kept.update(engine_broken=observed["engine_broken"], probe_ids=sorted(required))
    if original_complete and current_complete and current == previous:
        kept.update({key: observed[key] for key in ("counted", "counts") if key in observed})
    return kept


def capture_observations(rig, entry, paths, pooled=False):
    """Match the old counts and probe to the inputs selected for this judgment."""
    observed = carried(entry)
    if not observed:
        return {}
    current = rig.run_of("", paths, include_ids=True)
    ids = current.get("evidence_ids", {})
    previous = entry.get("evidence_ids", {})
    if any(path in previous and path not in ids for path in paths):
        rig.log("rejudge: missing capture identity for %s; retaining its historical verdict" % entry.get("evidence"))
        return None
    if previous and pooled:
        return pooled_observations(entry, ids, observed)
    if previous:
        if not all(ids.get(path) and ids[path] == previous.get(path) for path in paths):
            return {}
    else:
        # Before file IDs, use the recorded run and the rotation history.
        # A minute and commit cannot distinguish two captures in the same minute.
        if pooled:
            cited = [path.strip() for path in (entry.get("evidence") or "").split(",") if path.strip()]
            if not cited or not set(cited) <= set(paths):
                return {}
            current = rig.run_of("", cited)
        for field in ("commit", "date"):
            if entry.get(field) is not None and entry[field] != current[field]:
                return {}
        ledger = rig.read_json("runs.json", {})
        for path in cited if pooled else paths:
            stem, suffix = os.path.splitext(path)
            archive = re.compile(re.escape(stem) + r"-\d{8}-\d{6}(?:-\d+)?" + re.escape(suffix) + "$")
            for match in glob.glob(os.path.join(rig.out, glob.escape(stem) + "-*" + glob.escape(suffix))):
                name = os.path.relpath(match, rig.out)
                if archive.fullmatch(name) and (not entry.get("date") or not ledger.get(name, {}).get("date")
                                                or ledger[name]["date"] == entry["date"]):
                    rig.log("rejudge: %s has indistinguishable historical captures" % path)
                    return None
    return observed


def legacy_group_inputs(rig, before, cited, paths):
    """Identify the one historical combination with this row's commit(s) and date."""
    from rig import kept_versions
    runs = rig.read_json("runs.json", {})
    choices = []
    for path in cited:
        stem, suffix = os.path.splitext(path)
        base = re.sub(r"-\d{8}-\d{6}(?:-\d+)?$", "", stem) + suffix
        archive = re.compile(re.escape(base[:-len(suffix)]) + r"-\d{8}-\d{6}(?:-\d+)?" + re.escape(suffix))
        versions = {path}
        if base == path:
            versions.update(name for _, name in kept_versions(rig.out, base))
            versions.update(name for name in runs if archive.fullmatch(name))
        if any(not runs.get(p, {}).get("commit") or not runs[p].get("date") for p in versions):
            return []
        choices.append([p for p in versions if runs[p]["date"] <= before["date"]
                        and runs[p]["commit"] in before["commit"].split(", ")])
    match = []
    for candidate in itertools.product(*choices):
        commits = ", ".join(sorted({runs[p]["commit"] for p in candidate}))
        if commits == before["commit"] and max(runs[p]["date"] for p in candidate) == before["date"]:
            if match:
                return []
            match = candidate
    if not match or not set(match) <= set(paths):
        return []
    # Give a verified legacy input an ID before a later replay expands its row.
    # Its runs.json record follows the file when keep_earlier rotates it.
    for path in match:
        if not runs[path].get("file_id") and not runs[path].get("capture"):
            runs[path]["file_id"] = uuid.uuid4().hex
    rig.write_json_atomic("runs.json", runs)
    return match


def grouped_observations(rig, item, paths, summary=None, derived=None):
    """Carry observations from the original raw inputs of a soak or factory row."""
    before = rig.read_json("verdicts.json", {}).get(item)
    if not before:
        return {}
    cited = [p.strip() for p in before.get("evidence", "").split(",") if p.strip() and "*" not in p]
    stored = before.get("evidence_ids", {})
    if derived in cited:
        cited.remove(derived)
        # Earlier soak rejudgments dated their verdict by the summary alone.
        if set(stored) == {summary}:
            cited = [summary]
    if stored:
        ids = rig.run_of("", paths, include_ids=True).get("evidence_ids", {})
        return pooled_observations(before, ids, carried(before), original_complete=set(stored) == set(cited),
                                   current_complete=set(ids) == set(paths))
    observed = carried(before)
    if not observed or not cited or not before.get("commit") or not before.get("date"):
        return {}
    matched = legacy_group_inputs(rig, before, cited, paths)
    if not matched:
        return {}
    ids = rig.run_of("", matched, include_ids=True)["evidence_ids"]
    if set(matched) != set(paths):
        observed = {key: value for key, value in observed.items() if key == "engine_broken"}
    if observed.get("engine_broken"):
        observed["probe_ids"] = sorted(ids.values())
    return observed


def capture_probe(rig, item, paths, sources, live_source):
    """The engine observation of a selected capture, including a uniquely matched older verdict."""
    if isinstance(rig, SelectedRows) and item not in rig.items:
        return {}
    for path, data in sources.items():
        graph = data.get("engine_broken")
        if not graph and path == live_source:
            graph = rig.engine_broken
        if isinstance(graph, (list, tuple)) and len(graph) == 2 and all(isinstance(s, str) for s in graph):
            ids = rig.run_of("", [path], include_ids=True).get("evidence_ids", {})
            return {"engine_broken": list(graph), "probe_ids": list(ids.values()), "probe_on_pass": True}
    kept = grouped_observations(rig, item, paths)
    # These judgments retain a pending reading with its probe on live runs.
    kept.update(engine_broken=kept.get("engine_broken"), probe_on_pass=True)
    return kept


class SelectedRows:
    """Run an existing group judge while allowing only its selected rows to be written."""
    def __init__(self, rig, items):
        self.rig = rig
        self.items = items
        self.written = []

    def __getattr__(self, name):
        return getattr(self.rig, name)

    def verdict(self, item, *args, **kwargs):
        if item in self.items:
            self.rig.verdict(item, *args, **kwargs)
            self.written.append(item)


def rests_on_file(path, args, kwargs):
    """Whether a Rig.verdict call's row is judged on `path`: its
    judged_from, else its evidence (Rig.verdict's order: verdict, what,
    evidence, override, judged_from)."""
    evidence = kwargs.get("evidence", args[2] if len(args) > 2 else "")
    judged = kwargs.get("judged_from", args[4] if len(args) > 4 else None)
    names = judged if judged is not None else evidence
    if isinstance(names, str):
        names = names.split(",")
    return path in [str(name).strip() for name in names or []]


class KeepOverrides:
    """Run an offline judge step (`sections.OFFLINE`, saved evidence judged
    again), or a live step's verdicts, while leaving every hand override as
    it is, logged under `caller` (#1800). `measured`: the file the live step
    measured; a row judged on it (rests_on_file) is the step's own and
    replaced, any other is a rejudge. `items`: the rows guarded (all when
    None). `drop` (`--drop-override`'s reason) drops the overrides of the
    rows in `drop_items` (every row written when None: rejudge's named
    items), each logged as it is written again. `written` and `dropped`:
    the rows the step wrote and those whose overrides it dropped, so a
    named row it never dropped is reported (unreported_drops)."""
    def __init__(self, rig, caller="rejudge", items=None, drop=None, measured=None, drop_items=None):
        self.rig, self.caller, self.items, self.drop = rig, caller, items, drop
        self.measured, self.drop_items = measured, drop_items
        self.written, self.dropped = set(), set()

    def __getattr__(self, name):
        return getattr(self.rig, name)

    def verdict(self, item, *args, **kwargs):
        self.written.add(item)
        guarded = self.items is None or item in self.items
        reason = guarded and not (self.measured and rests_on_file(self.measured, args, kwargs)) and \
            (self.rig.read_json("verdicts.json", {}).get(item) or {}).get("override")
        if reason and self.drop and (self.drop_items is None or item in self.drop_items):
            self.rig.log("%s %s: the hand override (%s) dropped on purpose: %s" % (self.caller, item, reason,
                                                                                  self.drop))
            self.dropped.add(item)
        elif reason:
            self.rig.log("%s %s: a hand override (%s): left as it is" % (self.caller, item, reason))
            return
        self.rig.verdict(item, *args, **kwargs)

    def unreported_drops(self):
        """Each row in `drop_items` whose override the step did not drop,
        logged by name with why (never written, or no override to drop);
        returns them (#1800: a mistyped item is never taken as dropped)."""
        missed = [item for item in self.drop_items or [] if item not in self.dropped]
        for item in missed:
            why = "it had no hand override" if item in self.written else "the step does not write it"
            self.rig.log("%s %s: named in --drop-items, but %s: nothing dropped" % (self.caller, item, why))
        return missed


def rejudge(rig, only=None, drop_override=None):
    """Each entry and group judged again from its saved files (all, or the
    items in `only`); returns the items written. First every recurrence is
    pointed at the file that holds it (rig.relocate_recurrences: one a run
    recorded names a file a later run of that name moved aside).
    `drop_override`: the reason a person gave to drop the hand overrides
    of the items in `only` (named, never all), each logged; a row nothing
    judges again keeps its override."""
    if drop_override and not only:
        raise ValueError("an override is dropped only for the items named")
    import rig as rig_module
    rig = copy.copy(rig)
    rig.engine_broken = rig.counting = None  # replay reads observations from saved captures
    if drop_override:
        rig = KeepOverrides(rig, "rejudge", drop=drop_override)  # each drop logged as its row is written
    recurrences, changed = rig_module.relocate_recurrences(rig.out, rig.read_json("recurrences.json", {}))
    if changed:
        rig.write_results(recurrences=recurrences)
        rig.log("rejudge: recurrences pointed at the kept files that hold them")
    done = []
    for item, evidence, run in ENTRIES:
        if only and item not in only:
            continue
        if overridden(rig, item, drop=drop_override):
            continue
        out = rig.read_json(evidence, None)
        if out is None:
            rig.log("rejudge %s: no %s" % (item, evidence))
            continue
        if not rests_on(rig, item, evidence):
            rig.log("rejudge %s: its verdict rests on other evidence than %s: left as it is" % (item, evidence))
            continue
        if item not in ("7.2", "7.3", "7.4", "17.10") or legacy_proxy(item, out):
            say_missing(rig, [item])
        verdict, what = run(rig, out)
        before = rig.read_json("verdicts.json", {}).get(item) or {}
        kept = capture_observations(rig, before, [evidence])
        if kept is None:
            continue
        rig.verdict(item, verdict, what, evidence=before.get("evidence") or evidence, judged_from=evidence, kept=kept)
        done.append(item)
    for items, files, run in GROUPS:
        if only and not set(items) & set(only):
            continue
        present = sorted(os.path.relpath(path, rig.out) for f in files for path in glob.glob(os.path.join(rig.out, f)))
        if not present:
            rig.log("rejudge %s: no %s" % (", ".join(items), " or ".join(files)))
            continue
        selected = []
        for item in items:
            if only and item not in only:
                continue
            if overridden(rig, item, drop=drop_override):
                continue
            if any(rests_on(rig, item, path) for path in present):
                selected.append(item)
            else:
                rig.log("rejudge %s: its verdict rests on other evidence than %s: left as it is" % (item, present[0]))
        if selected:
            say_missing(rig, selected)
            rows = SelectedRows(rig, selected)
            run(rows)
            done.extend(rows.written)
    for item in only if drop_override else ():
        if (rig.read_json("verdicts.json", {}).get(item) or {}).get("override"):
            rig.log("rejudge %s: nothing judged it again from saved files: its hand override stays" % item)
    return done
